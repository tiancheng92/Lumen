use ort::session::Session;
use ort::value::{Tensor, TensorElementType};
use serde::Serialize;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::ExitCode;

const HEIGHT: usize = 48;
const MIN_WIDTH: usize = 320;
const MAX_WIDTH: usize = 4096;

#[derive(Serialize)]
struct Line {
    text: String,
    score: f32,
}

// The helper only loads its packaged resources, or the adjacent files in the test build.
fn resources(exe: &Path) -> Option<(PathBuf, PathBuf)> {
    let dir = exe.parent()?;
    let (libraries, data) = match dir.file_name()?.to_str()? {
        "Helpers" if dir.parent()?.file_name()? == "Contents" => {
            let contents = dir.parent()?;
            (contents.join("Frameworks"), contents.join("Resources"))
        }
        "build" => (dir.to_owned(), dir.to_owned()),
        _ => return None,
    };
    Some((
        libraries.join("libonnxruntime.dylib"),
        data.join("PaddleOCR"),
    ))
}

struct Recognizer {
    session: Session,
    labels: Vec<String>,
}

impl Recognizer {
    fn open() -> Result<Self, Failure> {
        let exe = std::env::current_exe().map_err(|_| Failure::Resources)?;
        let (library, data) = resources(&exe).ok_or(Failure::Resources)?;
        let dict =
            std::fs::read_to_string(data.join("dict.txt")).map_err(|_| Failure::Dictionary)?;
        let labels = alphabet(&dict).ok_or(Failure::Dictionary)?;
        let env = ort::init_from(library)
            .map_err(|_| Failure::Runtime)?
            .with_telemetry(false)
            .build()
            .map_err(|_| Failure::Runtime)?;
        let session = Session::builder(&env)
            .map_err(|_| Failure::Session)?
            .with_intra_threads(4)
            .map_err(|_| Failure::Session)?
            .with_intra_op_spinning(false)
            .map_err(|_| Failure::Session)?
            .commit_from_file(data.join("rec.onnx"))
            .map_err(|_| Failure::Model)?;
        let ([input], [output]) = (session.inputs(), session.outputs()) else {
            return Err(Failure::Shape);
        };
        if input.dtype().tensor_type() != Some(TensorElementType::Float32)
            || output.dtype().tensor_type() != Some(TensorElementType::Float32)
            || !matches!(
                &input.dtype().tensor_shape().ok_or(Failure::Shape)?[..],
                [1 | -1, 3, 48, -1]
            )
            || !matches!(&output.dtype().tensor_shape().ok_or(Failure::Shape)?[..], [1 | -1, _, n] if *n == labels.len() as i64)
        {
            return Err(Failure::Shape);
        }
        Ok(Self { session, labels })
    }

    fn line(&mut self, pixels: &[[u8; 4]], width: usize) -> Option<(String, f32)> {
        let shape = [1, 3, HEIGHT, width.max(MIN_WIDTH)];
        let input = Tensor::from_array((shape, normalize(pixels, width))).ok()?;
        let outputs = self.session.run(ort::inputs![input]).ok()?;
        let output = outputs.values().next()?;
        let (dims, values) = output.try_extract_tensor::<f32>().ok()?;
        if !matches!(&dims[..], [1, t, n] if *t > 0 && *n == self.labels.len() as i64) {
            return None;
        }
        decode(&self.labels, values)
    }
}

fn alphabet(text: &str) -> Option<Vec<String>> {
    // CTC blank at index 0. Keep the ideographic space in the file and
    // append the ordinary space class used by Paddle's use_space_char.
    if text.is_empty() || text.contains('\0') || text.lines().any(str::is_empty) {
        return None;
    }
    let mut labels = vec![String::new()];
    labels.extend(text.lines().map(str::to_owned));
    labels.push(" ".into());
    Some(labels)
}

fn normalize(pixels: &[[u8; 4]], width: usize) -> Vec<f32> {
    // Packed BGRA -> planar BGR. Padding is zero in normalized coordinates.
    let stride = width.max(MIN_WIDTH);
    let plane = stride * HEIGHT;
    let mut input = vec![0.0; plane * 3];
    for (y, row) in pixels.chunks_exact(width).enumerate() {
        for (x, pixel) in row.iter().enumerate() {
            for c in 0..3 {
                input[c * plane + y * stride + x] = f32::from(pixel[c]) / 127.5 - 1.0;
            }
        }
    }
    input
}

fn decode(labels: &[String], values: &[f32]) -> Option<(String, f32)> {
    if labels.is_empty() || !values.len().is_multiple_of(labels.len()) {
        return None;
    }
    let mut text = String::new();
    let (mut last, mut sum, mut count) = (0, 0.0, 0);
    for step in values.chunks_exact(labels.len()) {
        let mut best = 0;
        for i in 1..step.len() {
            if step[i] > step[best] {
                best = i;
            }
        }
        if !(0.0..=1.0).contains(&step[best]) {
            return None;
        }
        if best != 0 && best != last {
            text.push_str(&labels[best]);
            sum += step[best];
            count += 1;
        }
        last = best;
    }
    Some((text, sum / count.max(1) as f32))
}

fn read_frame(input: &mut impl Read, pixels: &mut Vec<[u8; 4]>) -> io::Result<Option<usize>> {
    // Only EOF between requests is valid. A truncated width or bitmap is a protocol error.
    let mut header = [0; 4];
    if input.read(&mut header[..1])? == 0 {
        return Ok(None);
    }
    input.read_exact(&mut header[1..])?;
    let width = u32::from_le_bytes(header) as usize;
    if !(1..=MAX_WIDTH).contains(&width) {
        return Err(io::ErrorKind::InvalidData.into());
    }
    pixels.resize(width * HEIGHT, [0; 4]);
    input.read_exact(pixels.as_flattened_mut())?;
    Ok(Some(width))
}

// Stable exit codes let the launcher diagnose failures without reading model output or paths.
#[derive(Debug)]
#[repr(u8)]
enum Failure {
    Arguments = 10,
    Resources = 11,
    Dictionary = 12,
    Runtime = 13,
    Session = 14,
    Model = 15,
    Shape = 16,
    Input = 17,
    Inference = 18,
    Output = 19,
}

fn run() -> Result<(), Failure> {
    if std::env::args_os().len() != 1 {
        return Err(Failure::Arguments);
    }
    let mut recognizer = Recognizer::open()?;
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    let mut pixels = Vec::new();
    while let Some(width) = read_frame(&mut input, &mut pixels).map_err(|_| Failure::Input)? {
        let (text, score) = recognizer.line(&pixels, width).ok_or(Failure::Inference)?;
        serde_json::to_writer(&mut output, &Line { text, score }).map_err(|_| Failure::Output)?;
        output
            .write_all(b"\n")
            .and_then(|_| output.flush())
            .map_err(|_| Failure::Output)?;
    }
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(stage) => {
            eprintln!("ocr:{stage:?}");
            ExitCode::from(stage as u8)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ctc_repeats_spaces_and_mean_confidence() {
        let labels = alphabet("\u{3000}\r\n中\r\nA\r\n").unwrap();
        assert_eq!(labels, ["", "\u{3000}", "中", "A", " "]);
        let mut values = Vec::new();
        for (class, probability) in [(2, 0.8), (2, 0.9), (0, 1.0), (2, 0.7), (4, 0.9), (3, 0.6)] {
            let mut row = [0.0; 5];
            row[class] = probability;
            values.extend(row);
        }
        let (text, score) = decode(&labels, &values).unwrap();
        assert_eq!(text, "中中 A");
        assert!((score - 0.75).abs() < 1e-6);
        assert_eq!(
            decode(&labels, &[1.0, 0.0, 0.0, 0.0, 0.0]),
            Some((String::new(), 0.0))
        );
        assert!(decode(&labels, &values[1..]).is_none());
        assert!(alphabet("").is_none());
        assert!(alphabet("A\n\nB").is_none());
    }

    #[test]
    fn planar_bgr_and_per_row_padding() {
        for width in [1, 319, 320, 321, MAX_WIDTH] {
            let input = normalize(&vec![[255, 64, 0, 255]; width * HEIGHT], width);
            let stride = width.max(MIN_WIDTH);
            let plane = HEIGHT * stride;
            assert_eq!(input.len(), plane * 3);
            for row in [0, HEIGHT - 1] {
                let last = row * stride + width - 1;
                assert_eq!(input[last], 1.0);
                assert_eq!(input[plane + last], 64.0 / 127.5 - 1.0);
                assert_eq!(input[2 * plane + last], -1.0);
                if width < stride {
                    assert_eq!(input[last + 1], 0.0);
                    assert_eq!(input[2 * plane + last + 1], 0.0);
                }
            }
        }
    }

    #[test]
    fn framed_input_requires_complete_rows_and_valid_widths() {
        let mut pixels = Vec::new();
        let mut data = Vec::new();
        for width in [320_u32, 1] {
            data.extend(width.to_le_bytes());
            data.extend(vec![127; width as usize * HEIGHT * 4]);
        }
        let mut input = &data[..];
        for width in [320, 1] {
            assert_eq!(read_frame(&mut input, &mut pixels).unwrap(), Some(width));
            assert_eq!(pixels.len(), width * HEIGHT);
            assert_eq!(pixels.last(), Some(&[127; 4]));
        }
        assert_eq!(read_frame(&mut input, &mut pixels).unwrap(), None);
        for bad in [&data[..3], &data[..5], &[0, 0, 0, 0], &[1, 16, 0, 0]] {
            assert!(read_frame(&mut &bad[..], &mut pixels).is_err());
        }
    }

    #[test]
    fn only_resolves_bundle_or_build_paths() {
        let (lib, data) = resources(Path::new("/x/Contents/Helpers/LumenOCR")).unwrap();
        assert_eq!(
            lib,
            Path::new("/x/Contents/Frameworks/libonnxruntime.dylib")
        );
        assert_eq!(data, Path::new("/x/Contents/Resources/PaddleOCR"));
        let (lib, data) = resources(Path::new("/x/build/LumenOCR")).unwrap();
        assert_eq!(lib, Path::new("/x/build/libonnxruntime.dylib"));
        assert_eq!(data, Path::new("/x/build/PaddleOCR"));
        assert!(resources(Path::new("/x/Helpers/LumenOCR")).is_none());
        assert!(resources(Path::new("/x/LumenOCR")).is_none());
    }
}
