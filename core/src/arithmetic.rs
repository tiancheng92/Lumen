pub(crate) fn evaluate(input: &str) -> Option<Result<f64, &'static str>> {
    if input.len() > 512 {
        return None;
    }
    let normalized: String = input
        .chars()
        .map(|c| match c {
            '×' => '*',
            '÷' => '/',
            '−' => '-',
            // Full-width ASCII from Chinese and Japanese input methods.
            '！'..='～' => char::from(b'!' + (c as u32 - '！' as u32) as u8),
            _ => c,
        })
        .collect();
    let mut parser = Parser {
        rest: &normalized,
        calculated: false,
        error: None,
    };
    let value = parser.expression(1, 0)?;
    // Leave partial expressions, ordinary numbers and filenames to the search engine.
    (parser.calculated && parser.rest.trim().is_empty())
        .then_some(parser.error.map_or(Ok(value), Err))
}

struct Parser<'a> {
    rest: &'a str,
    calculated: bool,
    error: Option<&'static str>,
}

impl Parser<'_> {
    fn number(&mut self) -> Option<f64> {
        let start = self.rest;
        self.rest = start.trim_start_matches(|c: char| c.is_ascii_digit() || c == '.');
        if let Some(exponent) = self.rest.strip_prefix(['e', 'E']) {
            self.rest = exponent
                .strip_prefix(['+', '-'])
                .unwrap_or(exponent)
                .trim_start_matches(|c: char| c.is_ascii_digit());
        }
        start[..start.len() - self.rest.len()].parse().ok()
    }

    fn expression(&mut self, minimum: u8, depth: u8) -> Option<f64> {
        if depth >= 32 {
            return None;
        }
        self.rest = self.rest.trim_start();
        let mut value = if let Some(tail) = self.rest.strip_prefix('(') {
            self.rest = tail;
            let inner = self.expression(1, depth + 1)?;
            self.rest = self.rest.trim_start().strip_prefix(')')?;
            inner
        } else if let Some(tail) = self.rest.strip_prefix(['+', '-']) {
            let negative = self.rest.starts_with('-');
            self.rest = tail;
            let operand = self.expression(3, depth + 1)?;
            if negative { -operand } else { operand }
        } else {
            self.number()?
        };
        if let Some(tail) = self.rest.trim_start().strip_prefix('%') {
            self.rest = tail;
            self.calculated = true;
            value /= 100.0;
        }
        loop {
            if value.is_nan() {
                self.error.get_or_insert("结果不是实数");
            } else if value.is_infinite() {
                self.error.get_or_insert("数值超出计算范围");
            }
            self.rest = self.rest.trim_start();
            let Some(&op) = self.rest.as_bytes().first() else {
                break;
            };
            let priority = match op {
                b'+' | b'-' => 1,
                b'*' | b'/' => 2,
                b'^' => 3,
                _ => break,
            };
            if priority < minimum {
                break;
            }
            self.calculated = true;
            self.rest = &self.rest[1..];
            // Powers group to the right, all other binary operators to the left.
            let right =
                self.expression(if op == b'^' { priority } else { priority + 1 }, depth + 1)?;
            value = match op {
                b'+' => value + right,
                b'-' => value - right,
                b'*' => value * right,
                b'/' => {
                    if right == 0.0 {
                        self.error.get_or_insert("除数不能为零");
                    }
                    value / right
                }
                _ => value.powf(right),
            };
        }
        Some(value)
    }
}

#[cfg(test)]
mod tests {
    use super::evaluate;

    #[test]
    fn precedence_and_numeric_forms() {
        for (input, result) in [
            ("1+2*3", 7.0),
            (" （１ ＋ ２）×３ ÷ ２", 4.5),
            ("8 / 2 / 2 - 1 - 2", -1.0),
            ("−2^2", -4.0),
            ("(-2)^2", 4.0),
            ("2^-2", 0.25),
            ("2^3^2", 512.0),
            ("1e-2 * 100 + .25", 1.25),
            ("80 * 25%", 20.0),
        ] {
            assert_eq!(evaluate(input), Some(Ok(result)), "{input}");
        }
    }

    #[test]
    fn only_complete_expressions_take_part_in_search() {
        for input in [
            "",
            "123",
            "-.2",
            "1e-3",
            "1+",
            "1 2+3",
            "2..1+2",
            "2*()",
            "1/0+",
            "(1+2",
            "1/0.txt",
            "/1/2",
            "1+2.txt",
            "100GB to Bytes",
            "2+3)(",
            "2+3🦀",
        ] {
            assert_eq!(evaluate(input), None, "{input}");
        }
        assert_eq!(evaluate(&format!("{}2+3", "-".repeat(50))), None);
        assert_eq!(evaluate(&format!("{}2", "1+".repeat(300))), None);
        assert_eq!(evaluate("1/(2-2)"), Some(Err("除数不能为零")));
        assert_eq!(evaluate("10^400"), Some(Err("数值超出计算范围")));
        assert_eq!(evaluate("(-2)^0.5"), Some(Err("结果不是实数")));
    }
}
