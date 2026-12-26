use std::f64::consts::{E, PI, TAU};

pub(crate) fn evaluate(input: &str) -> Option<Result<f64, &'static str>> {
    if input.len() > 512 {
        return None;
    }
    let mut normalized = String::with_capacity(input.len());
    for c in input.chars() {
        match c {
            '×' => normalized.push('*'),
            '÷' => normalized.push('/'),
            '−' => normalized.push('-'),
            'π' | 'Π' => normalized.push_str("pi"),
            'τ' => normalized.push_str("tau"),
            // Full-width ASCII from Chinese and Japanese input methods.
            '！'..='～' => normalized.push(char::from(b'!' + (c as u32 - '！' as u32) as u8)),
            _ => normalized.push(c),
        }
    }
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

enum BinaryOp {
    Add,
    Sub,
    Mul,
    Div,
    Mod,
    Pow,
}

impl<'a> Parser<'a> {
    fn number(&mut self) -> Option<f64> {
        let start = self.rest;
        self.rest = start.trim_start_matches(|c: char| c.is_ascii_digit() || c == '.');
        if self.rest.len() == start.len() {
            return None;
        }
        if let Some(exponent) = self.rest.strip_prefix(['e', 'E']) {
            let after_sign = exponent.strip_prefix(['+', '-']).unwrap_or(exponent);
            let after_digits = after_sign.trim_start_matches(|c: char| c.is_ascii_digit());
            // Only consume exponent if at least one digit follows e/E[+-].
            if after_digits.len() < after_sign.len() {
                self.rest = after_digits;
            }
        }
        start[..start.len() - self.rest.len()].parse().ok()
    }

    fn identifier(&mut self) -> Option<&'a str> {
        let first = self.rest.chars().next()?;
        if !first.is_ascii_alphabetic() {
            return None;
        }
        let end = self
            .rest
            .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
            .unwrap_or(self.rest.len());
        let ident = &self.rest[..end];
        self.rest = &self.rest[end..];
        Some(ident)
    }

    fn consume_word(&mut self, word: &str) -> bool {
        let trimmed = self.rest.trim_start();
        let Some(prefix) = trimmed.as_bytes().get(..word.len()) else {
            return false;
        };
        if !prefix.eq_ignore_ascii_case(word.as_bytes()) {
            return false;
        }
        let after = &trimmed[word.len()..];
        if after
            .chars()
            .next()
            .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_')
        {
            return false;
        }
        self.rest = after;
        true
    }

    fn starts_primary(s: &str) -> bool {
        let s = s.trim_start();
        let Some(ch) = s.chars().next() else {
            return false;
        };
        if ch.is_ascii_digit() || ch == '.' || ch == '(' {
            return true;
        }
        if !ch.is_ascii_alphabetic() {
            return false;
        }
        // Keyword operators (mod / deg / rad) after `%` mean `%` is postfix `/ 100`, not binary modulo.
        for kw in ["mod", "deg", "rad"] {
            if let Some(prefix) = s.as_bytes().get(..kw.len())
                && prefix.eq_ignore_ascii_case(kw.as_bytes())
                && !s[kw.len()..]
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_')
            {
                return false;
            }
        }
        true
    }

    fn parse_function(&mut self, name: &str, depth: u8) -> Option<f64> {
        if depth >= 32 {
            return None;
        }
        self.rest = self.rest.trim_start().strip_prefix('(')?;
        let mut args = Vec::with_capacity(2);
        self.rest = self.rest.trim_start();
        if self.rest.starts_with(')') {
            return None;
        }
        loop {
            let arg = self.expression(1, depth + 1)?;
            args.push(arg);
            self.rest = self.rest.trim_start();
            if let Some(tail) = self.rest.strip_prefix(',') {
                self.rest = tail;
                if args.len() >= 16 {
                    return None;
                }
            } else if let Some(tail) = self.rest.strip_prefix(')') {
                self.rest = tail;
                break;
            } else {
                return None;
            }
        }
        self.calculated = true;
        self.eval_function(name, &args)
    }

    fn eval_function(&mut self, name: &str, args: &[f64]) -> Option<f64> {
        let lower = name.to_ascii_lowercase();
        let snap_zero = |v: f64| if v.abs() < 1e-14 { 0.0 } else { v };
        match (lower.as_str(), args) {
            ("sqrt", [x]) => {
                if *x < 0.0 {
                    self.error.get_or_insert("负数不能开平方");
                }
                Some(x.sqrt())
            }
            ("cbrt", [x]) => Some(x.cbrt()),
            ("abs", [x]) => Some(x.abs()),
            ("floor", [x]) => Some(x.floor()),
            ("ceil", [x]) => Some(x.ceil()),
            ("round", [x]) => Some(x.round()),
            ("trunc", [x]) => Some(x.trunc()),
            ("sign", [x]) => Some(if *x > 0.0 {
                1.0
            } else if *x < 0.0 {
                -1.0
            } else {
                0.0
            }),
            ("ln", [x]) => {
                if *x <= 0.0 {
                    self.error.get_or_insert("对数真数必须大于零");
                }
                Some(x.ln())
            }
            ("log" | "log10", [x]) => {
                if *x <= 0.0 {
                    self.error.get_or_insert("对数真数必须大于零");
                }
                Some(x.log10())
            }
            ("log", [x, base]) => {
                if *x <= 0.0 || *base <= 0.0 || (*base - 1.0).abs() < f64::EPSILON {
                    self.error.get_or_insert("对数参数无效");
                }
                Some(x.log(*base))
            }
            ("log2", [x]) => {
                if *x <= 0.0 {
                    self.error.get_or_insert("对数真数必须大于零");
                }
                Some(x.log2())
            }
            ("exp", [x]) => Some(x.exp()),
            ("sin", [x]) => Some(snap_zero(x.sin())),
            ("cos", [x]) => Some(snap_zero(x.cos())),
            ("tan", [x]) => {
                if x.cos().abs() < 1e-14 {
                    self.error.get_or_insert("正切在此角度无定义");
                    Some(f64::NAN)
                } else {
                    Some(snap_zero(x.tan()))
                }
            }
            ("asin", [x]) => {
                if x.abs() > 1.0 {
                    self.error.get_or_insert("反三角函数参数需在 [-1, 1] 之间");
                }
                Some(x.asin())
            }
            ("acos", [x]) => {
                if x.abs() > 1.0 {
                    self.error.get_or_insert("反三角函数参数需在 [-1, 1] 之间");
                }
                Some(x.acos())
            }
            ("atan", [x]) => Some(x.atan()),
            ("atan2", [y, x]) => Some(y.atan2(*x)),
            ("sinh", [x]) => Some(x.sinh()),
            ("cosh", [x]) => Some(x.cosh()),
            ("tanh", [x]) => Some(x.tanh()),
            ("rad", [x]) => Some(x.to_radians()),
            ("deg", [x]) => Some(x.to_degrees()),
            ("pow", [a, b]) => Some(a.powf(*b)),
            ("hypot", [a, b]) => Some(a.hypot(*b)),
            ("mod", [a, b]) => {
                if *b == 0.0 {
                    self.error.get_or_insert("除数不能为零");
                }
                Some(a.rem_euclid(*b))
            }
            ("gcd", [a, b]) => {
                if a.fract() != 0.0 || b.fract() != 0.0 || a.abs() > 9e15 || b.abs() > 9e15 {
                    self.error.get_or_insert("最大公约数仅支持整数");
                    return Some(0.0);
                }
                let mut x = a.abs() as u64;
                let mut y = b.abs() as u64;
                while y != 0 {
                    let r = x % y;
                    x = y;
                    y = r;
                }
                Some(x as f64)
            }
            ("lcm", [a, b]) => {
                if a.fract() != 0.0 || b.fract() != 0.0 || a.abs() > 9e15 || b.abs() > 9e15 {
                    self.error.get_or_insert("最小公倍数仅支持整数");
                    return Some(0.0);
                }
                let x = a.abs() as u128;
                let y = b.abs() as u128;
                if x == 0 || y == 0 {
                    return Some(0.0);
                }
                let mut gx = x;
                let mut gy = y;
                while gy != 0 {
                    let r = gx % gy;
                    gx = gy;
                    gy = r;
                }
                Some(((x / gx) * y) as f64)
            }
            ("min", args) if !args.is_empty() => {
                Some(args.iter().copied().fold(f64::INFINITY, f64::min))
            }
            ("max", args) if !args.is_empty() => {
                Some(args.iter().copied().fold(f64::NEG_INFINITY, f64::max))
            }
            ("sum", args) if !args.is_empty() => Some(args.iter().copied().sum()),
            ("avg" | "mean", args) if !args.is_empty() => {
                Some(args.iter().copied().sum::<f64>() / args.len() as f64)
            }
            _ => None,
        }
    }

    fn factorial(&mut self, value: f64) -> f64 {
        if !value.is_finite() || value < 0.0 || value.fract() != 0.0 {
            self.error.get_or_insert("阶乘仅支持非负整数");
            return f64::NAN;
        }
        let n = value as u64;
        if n > 170 {
            self.error.get_or_insert("数值超出计算范围");
            return f64::INFINITY;
        }
        let mut acc = 1.0_f64;
        for i in 2..=n {
            acc *= i as f64;
        }
        acc
    }

    fn peek_binary_op(&self) -> Option<(BinaryOp, u8, usize)> {
        let trimmed = self.rest.trim_start();
        let leading = self.rest.len() - trimmed.len();
        let first = *trimmed.as_bytes().first()?;
        match first {
            b'+' => Some((BinaryOp::Add, 1, leading + 1)),
            b'-' => Some((BinaryOp::Sub, 1, leading + 1)),
            b'*' => Some((BinaryOp::Mul, 2, leading + 1)),
            b'/' => Some((BinaryOp::Div, 2, leading + 1)),
            b'^' => Some((BinaryOp::Pow, 3, leading + 1)),
            b'%' => Some((BinaryOp::Mod, 2, leading + 1)),
            b'm' | b'M' => {
                if trimmed
                    .as_bytes()
                    .get(..3)
                    .is_some_and(|b| b.eq_ignore_ascii_case(b"mod"))
                    && !trimmed[3..]
                        .chars()
                        .next()
                        .is_some_and(|c| c.is_ascii_alphanumeric() || c == '_')
                {
                    Some((BinaryOp::Mod, 2, leading + 3))
                } else {
                    None
                }
            }
            _ => None,
        }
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
        } else if let Some(ident) = self.identifier() {
            if self.rest.trim_start().starts_with('(') {
                self.parse_function(ident, depth + 1)?
            } else if ident.eq_ignore_ascii_case("pi") {
                PI
            } else if ident.eq_ignore_ascii_case("e") {
                E
            } else if ident.eq_ignore_ascii_case("tau") {
                TAU
            } else {
                return None;
            }
        } else {
            self.number()?
        };

        // Postfix operators: !, ° / deg, rad, and % (when not followed by an RHS primary).
        loop {
            let trimmed = self.rest.trim_start();
            if let Some(tail) = trimmed.strip_prefix('!') {
                self.rest = tail;
                self.calculated = true;
                value = self.factorial(value);
            } else if let Some(tail) = trimmed.strip_prefix('°') {
                self.rest = tail;
                self.calculated = true;
                value = value.to_radians();
            } else if self.consume_word("deg") {
                self.calculated = true;
                value = value.to_radians();
            } else if self.consume_word("rad") {
                self.calculated = true;
            } else if let Some(tail) = trimmed.strip_prefix('%') {
                if Self::starts_primary(tail) {
                    break;
                }
                self.rest = tail;
                self.calculated = true;
                value /= 100.0;
            } else {
                break;
            }
        }

        loop {
            if value.is_nan() {
                self.error.get_or_insert("结果不是实数");
            } else if value.is_infinite() {
                self.error.get_or_insert("数值超出计算范围");
            }
            let Some((op, priority, consumed)) = self.peek_binary_op() else {
                break;
            };
            if priority < minimum {
                break;
            }
            self.calculated = true;
            self.rest = &self.rest[consumed..];
            // Powers group to the right, all other binary operators to the left.
            let next_min = match op {
                BinaryOp::Pow => priority,
                _ => priority + 1,
            };
            let right = self.expression(next_min, depth + 1)?;
            value = match op {
                BinaryOp::Add => value + right,
                BinaryOp::Sub => value - right,
                BinaryOp::Mul => value * right,
                BinaryOp::Div => {
                    if right == 0.0 {
                        self.error.get_or_insert("除数不能为零");
                    }
                    value / right
                }
                BinaryOp::Mod => {
                    if right == 0.0 {
                        self.error.get_or_insert("除数不能为零");
                        f64::NAN
                    } else {
                        value.rem_euclid(right)
                    }
                }
                BinaryOp::Pow => value.powf(right),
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
            ("50% + 25%", 0.75),
        ] {
            assert_eq!(evaluate(input), Some(Ok(result)), "{input}");
        }
    }

    #[test]
    fn scientific_functions_constants_factorial_and_mod() {
        let approx = |input: &str, expected: f64| {
            let actual = evaluate(input)
                .unwrap_or_else(|| panic!("expected Some for {input}"))
                .unwrap_or_else(|e| panic!("unexpected error for {input}: {e}"));
            assert!(
                (actual - expected).abs() < 1e-11,
                "{input}: expected {expected}, got {actual}"
            );
        };
        approx("sqrt(144)", 12.0);
        approx("cbrt(27)", 3.0);
        approx("log2(1024)", 10.0);
        approx("log(1000)", 3.0);
        approx("log(81, 3)", 4.0);
        approx("ln(e)", 1.0);
        approx("sin(30deg)", 0.5);
        approx("cos(60°)", 0.5);
        approx("cos(90deg)", 0.0);
        approx("tan(45deg)", 1.0);
        approx("abs(-5)", 5.0);
        approx("10!", 3_628_800.0);
        approx("0!", 1.0);
        approx("17 mod 5", 2.0);
        approx("17 % 5", 2.0);
        approx("-1 mod 5", 4.0);
        approx("mod(-1, 5)", 4.0);
        approx("50% mod 3", 0.5);
        approx("sin(50% deg)", (0.5_f64).to_radians().sin());
        approx("pi mod e", std::f64::consts::PI.rem_euclid(std::f64::consts::E));
        approx("Π%", std::f64::consts::PI / 100.0);
        approx("ｌｎ（ｅ）", 1.0);
        approx("pi * 5^2", std::f64::consts::PI * 25.0);
        approx("π * 2", std::f64::consts::TAU);
        approx("gcd(48, 18)", 6.0);
        approx("lcm(12, 18)", 36.0);
        approx("max(3, 9, 4)", 9.0);
        approx("avg(10, 20, 30)", 20.0);
        assert_eq!(evaluate("sqrt(-1)"), Some(Err("负数不能开平方")));
        assert_eq!(evaluate("ln(0)"), Some(Err("对数真数必须大于零")));
        assert_eq!(evaluate("(-3)!"), Some(Err("阶乘仅支持非负整数")));
        assert_eq!(evaluate("17 mod 0"), Some(Err("除数不能为零")));
        assert_eq!(evaluate("tan(90deg)"), Some(Err("正切在此角度无定义")));
    }

    #[test]
    fn only_complete_expressions_take_part_in_search() {
        for input in [
            "",
            "123",
            "-.2",
            "1e-3",
            "pi",
            "e",
            "sin",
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
            "hello!",
            "model",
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
