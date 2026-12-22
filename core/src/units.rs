#[derive(Debug, PartialEq)]
pub(crate) enum Conversion {
    Unit {
        amount: f64,
        from: &'static str,
        value: f64,
        unit: &'static str,
    },
    Currency {
        amount: f64,
        from: String,
        to: String,
    },
}

pub(crate) fn convert(input: &str) -> Option<Conversion> {
    if input.len() > 256 {
        return None;
    }
    let text = input.trim();
    let split = text.find(|c: char| !matches!(c, '0'..='9' | '.' | '-' | '+'))?;
    let amount = text[..split].parse::<f64>().ok()?;
    if !amount.is_finite() {
        return None;
    }
    let rest = text[split..].trim_start();
    let lower = rest.to_ascii_lowercase();
    // A separator may also occur inside a unit, e.g. "min in s" or "tonne to kg".
    for sep in ["to", "in", "转", "换算为", "换成", "换为"] {
        for (i, _) in lower.match_indices(sep) {
            let left = rest[..i].trim_end();
            let right = rest[i + sep.len()..].trim_start();
            if let (Some((a, from, scale)), Some((b, unit, target))) = (unit(left), unit(right)) {
                if a == b {
                    let value = (amount - offset(from)) * scale / target + offset(unit);
                    return value.is_finite().then_some(Conversion::Unit {
                        amount,
                        from,
                        value,
                        unit,
                    });
                }
            } else if let (Some(from), Some(to)) = (currency(left), currency(right)) {
                return Some(Conversion::Currency { amount, from, to });
            }
        }
    }
    None
}

fn currency(name: &str) -> Option<String> {
    let code = name.to_ascii_uppercase();
    Some(match code.as_str() {
        "美元" | "美金" => "USD".into(),
        "人民币" | "元" | "RMB" => "CNY".into(),
        "日元" | "日币" => "JPY".into(),
        "欧元" => "EUR".into(),
        "港币" | "港元" => "HKD".into(),
        "英镑" => "GBP".into(),
        "韩元" => "KRW".into(),
        "澳元" => "AUD".into(),
        "加元" => "CAD".into(),
        "新加坡元" | "新币" => "SGD".into(),
        "EUR" | "USD" | "JPY" | "CZK" | "DKK" | "GBP" | "HUF" | "PLN" | "RON" | "SEK" | "CHF"
        | "ISK" | "NOK" | "TRY" | "AUD" | "BRL" | "CAD" | "CNY" | "HKD" | "IDR" | "ILS" | "INR"
        | "KRW" | "MXN" | "MYR" | "NZD" | "PHP" | "SGD" | "THB" | "ZAR" => code,
        _ => return None,
    })
}

#[derive(PartialEq)]
enum Dimension {
    Data,
    Length,
    Mass,
    Time,
    Temperature,
    Volume,
    Speed,
    Area,
}

fn offset(unit: &str) -> f64 {
    match unit {
        "°F" => 32.0,
        "K" => 273.15,
        _ => 0.0,
    }
}

fn unit(raw: &str) -> Option<(Dimension, &'static str, f64)> {
    use Dimension::*;
    let lower = raw.to_ascii_lowercase();
    // Keep Gb (gigabits) distinct from GB while accepting lowercase gb for gigabytes.
    let name = match raw {
        "b" => "bit",
        "Kb" => "kbit",
        "Mb" => "mbit",
        "Gb" => "gbit",
        "Tb" => "tbit",
        "Pb" => "pbit",
        "Kib" => "kibit",
        "Mib" => "mibit",
        "Gib" => "gibit",
        "Tib" => "tibit",
        "Pib" => "pibit",
        _ => lower.as_str(),
    };
    Some(match name {
        "bit" | "bits" | "位" | "比特" => (Data, "bit", 0.125),
        "b" | "byte" | "bytes" | "字节" => (Data, "Bytes", 1.0),
        "kb" | "kilobyte" | "kilobytes" | "千字节" => (Data, "KB", 1e3),
        "mb" | "megabyte" | "megabytes" | "兆字节" => (Data, "MB", 1e6),
        "gb" | "gigabyte" | "gigabytes" | "吉字节" => (Data, "GB", 1e9),
        "tb" | "terabyte" | "terabytes" => (Data, "TB", 1e12),
        "pb" | "petabyte" | "petabytes" => (Data, "PB", 1e15),
        "kib" => (Data, "KiB", 1_024.0),
        "mib" => (Data, "MiB", 1_048_576.0),
        "gib" => (Data, "GiB", 1_073_741_824.0),
        "tib" => (Data, "TiB", 1_099_511_627_776.0),
        "pib" => (Data, "PiB", 1_125_899_906_842_624.0),
        "kbit" | "kbits" => (Data, "kbit", 1e3 / 8.0),
        "mbit" | "mbits" => (Data, "Mbit", 1e6 / 8.0),
        "gbit" | "gbits" => (Data, "Gbit", 1e9 / 8.0),
        "tbit" | "tbits" => (Data, "Tbit", 1e12 / 8.0),
        "pbit" | "pbits" => (Data, "Pbit", 1e15 / 8.0),
        "kibit" => (Data, "Kibit", 1_024.0 / 8.0),
        "mibit" => (Data, "Mibit", 1_048_576.0 / 8.0),
        "gibit" => (Data, "Gibit", 1_073_741_824.0 / 8.0),
        "tibit" => (Data, "Tibit", 1_099_511_627_776.0 / 8.0),
        "pibit" => (Data, "Pibit", 1_125_899_906_842_624.0 / 8.0),
        "mm" | "millimeter" | "millimeters" | "毫米" => (Length, "mm", 0.001),
        "cm" | "centimeter" | "centimeters" | "厘米" => (Length, "cm", 0.01),
        "m" | "meter" | "meters" | "metre" | "metres" | "米" => (Length, "m", 1.0),
        "km" | "kilometer" | "kilometers" | "千米" | "公里" => (Length, "km", 1000.0),
        "in" | "inch" | "inches" | "英寸" => (Length, "in", 0.0254),
        "ft" | "foot" | "feet" | "英尺" => (Length, "ft", 0.3048),
        "yd" | "yard" | "yards" | "码" => (Length, "yd", 0.9144),
        "mi" | "mile" | "miles" | "英里" => (Length, "mi", 1609.344),
        "mg" | "毫克" => (Mass, "mg", 0.001),
        "g" | "gram" | "grams" | "克" => (Mass, "g", 1.0),
        "kg" | "kilogram" | "kilograms" | "千克" | "公斤" => (Mass, "kg", 1000.0),
        "斤" | "市斤" => (Mass, "斤", 500.0),
        "lb" | "lbs" | "pound" | "pounds" | "磅" => (Mass, "lb", 453.59237),
        "oz" | "ounce" | "ounces" | "盎司" => (Mass, "oz", 28.349523125),
        "t" | "tonne" | "tonnes" | "吨" => (Mass, "t", 1e6),
        "ms" | "millisecond" | "milliseconds" | "毫秒" => (Time, "ms", 0.001),
        "s" | "sec" | "second" | "seconds" | "秒" => (Time, "s", 1.0),
        "min" | "mins" | "minute" | "minutes" | "分钟" | "分" => (Time, "min", 60.0),
        "h" | "hr" | "hrs" | "hour" | "hours" | "小时" | "时" => (Time, "h", 3600.0),
        "d" | "day" | "days" | "天" | "日" => (Time, "d", 86400.0),
        "wk" | "week" | "weeks" | "周" | "星期" => (Time, "wk", 604800.0),
        "c" | "°c" | "℃" | "celsius" | "摄氏度" => (Temperature, "°C", 1.0),
        "f" | "°f" | "℉" | "fahrenheit" | "华氏度" => (Temperature, "°F", 5.0 / 9.0),
        "k" | "kelvin" | "开尔文" => (Temperature, "K", 1.0),
        "ml" | "毫升" => (Volume, "mL", 0.001),
        "cm3" | "cm³" | "立方厘米" => (Volume, "cm³", 0.001),
        "l" | "liter" | "liters" | "litre" | "litres" | "升" => (Volume, "L", 1.0),
        "m3" | "m³" | "立方米" => (Volume, "m³", 1000.0),
        "km/h" | "kmh" | "kph" | "公里/小时" => (Speed, "km/h", 1.0),
        "m/s" | "米/秒" => (Speed, "m/s", 3.6),
        "mph" | "mi/h" => (Speed, "mph", 1.609344),
        "m²" | "m2" | "平方米" | "平米" => (Area, "m²", 1.0),
        "km²" | "km2" | "平方公里" | "平方千米" => (Area, "km²", 1e6),
        "ft²" | "ft2" | "sqft" | "平方英尺" => (Area, "ft²", 0.09290304),
        "ha" | "公顷" => (Area, "ha", 10000.0),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_compatible_units_only() {
        for (expression, expected, label) in [
            ("100GB to Bytes", 100_000_000_000.0, "Bytes"),
            ("1gbTOmb", 1000.0, "MB"),
            ("1GiB to B", 1_073_741_824.0, "Bytes"),
            ("8Gb to GB", 1.0, "GB"),
            ("1字节转bit", 8.0, "bit"),
            ("2in in cm", 5.08, "cm"),
            ("1.5mininseconds", 90.0, "s"),
            ("1公斤换算为斤", 2.0, "斤"),
            ("-40°F to °C", -40.0, "°C"),
            ("0℃转华氏度", 32.0, "°F"),
            ("273.15K to c", 0.0, "°C"),
            ("1m³toL", 1000.0, "L"),
            ("36km/h to m/s", 10.0, "m/s"),
        ] {
            let Some(Conversion::Unit { value, unit, .. }) = convert(expression) else {
                panic!("{expression}");
            };
            assert!((value - expected).abs() < 1e-9, "{expression} -> {value}");
            assert_eq!(unit, label);
        }
        for invalid in [
            "200usd",
            "2GB to",
            "100GB to kg",
            "report.pdf",
            "1in",
            "2min",
            "100USD to txt",
            "1xyz to usd",
            "1kg to usd",
            "1..2km to m",
            "NaNkg to lbs",
            "1 2USD to JPY",
            "1kg to g.exe",
            "1+2*3",
        ] {
            assert_eq!(convert(invalid), None, "{invalid}");
        }
    }

    #[test]
    fn requests_only_known_currency_pairs() {
        for (expression, from, to) in [
            ("200usd to jpy", "USD", "JPY"),
            ("200 美元换算为人民币", "USD", "CNY"),
            ("200hkd in INR", "HKD", "INR"),
        ] {
            assert_eq!(
                convert(expression),
                Some(Conversion::Currency {
                    amount: 200.0,
                    from: from.into(),
                    to: to.into(),
                })
            );
        }
    }
}
