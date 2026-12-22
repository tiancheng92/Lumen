use std::ffi::{CStr, CString, c_char};

fn format_json(input: &str, pretty: bool) -> Result<String, String> {
    // Validate first, then change only whitespace to preserve key order, duplicate keys and numbers.
    serde_json::from_str::<serde::de::IgnoredAny>(input).map_err(|e| {
        format!(
            "JSON 无效 · 第 {} 行，第 {} 列",
            e.line(),
            e.column().max(1)
        )
    })?;
    let mut output = String::with_capacity(input.len());
    let mut indent = String::new();
    let mut quoted = false;
    let mut escaped = false;
    for ch in input.chars() {
        if quoted {
            output.push(ch);
            if !escaped && ch == '"' {
                quoted = false;
            }
            escaped = !escaped && ch == '\\';
            continue;
        }
        if ch.is_ascii_whitespace() {
            continue;
        }
        if pretty {
            let open = output.ends_with(['[', '{']);
            let close = matches!(ch, ']' | '}');
            if close {
                indent.pop();
                indent.pop();
            }
            if !(open && close) && (open || close || output.ends_with(',')) {
                output.push('\n');
                output.push_str(&indent);
            } else if output.ends_with(':') {
                output.push(' ');
            }
            if matches!(ch, '[' | '{') {
                indent.push_str("  ");
            }
            if indent.len() > 512 || output.len() > 4 * 1024 * 1024 {
                return Err("格式化结果过大或嵌套过深，请切换到压缩模式".into());
            }
        }
        quoted = ch == '"';
        output.push(ch);
    }
    Ok(output)
}

#[unsafe(no_mangle)]
unsafe extern "C" fn lumen_format_json(
    input: *const c_char,
    pretty: bool,
    valid: *mut bool,
) -> *mut c_char {
    if input.is_null() || valid.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(input) = (unsafe { CStr::from_ptr(input) }).to_str() else {
        return std::ptr::null_mut();
    };
    let result = format_json(input, pretty);
    unsafe { *valid = result.is_ok() };
    CString::new(result.unwrap_or_else(|error| error))
        .unwrap()
        .into_raw()
}

#[test]
fn json_formatting_preserves_tokens() {
    let raw = r#"{ "b": [12345678901234567890123, "a , \" \\ : }", {}], "a": 1.00e3, "a": [] }"#;
    let pretty = format_json(raw, true).unwrap();
    assert!(pretty.starts_with("{\n  \"b\": [\n    12345678901234567890123,"));
    assert!(pretty.ends_with("    {}\n  ],\n  \"a\": 1.00e3,\n  \"a\": []\n}"));
    assert_eq!(
        format_json(&pretty, false).unwrap(),
        r#"{"b":[12345678901234567890123,"a , \" \\ : }",{}],"a":1.00e3,"a":[]}"#
    );
    assert!(format_json("[0,\n]", true).unwrap_err().contains("第 2 行"));
    for raw in ["{", "true false", "[01]", r#""\q""#, ""] {
        assert!(format_json(raw, false).is_err(), "{raw}");
    }
}
