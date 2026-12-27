//! `Retry-After` parsing using only `std`.
//!
//! `parse_retry_after` returns the absolute Unix timestamp at which a route
//! may be retried again:
//!
//! * delay-seconds (`Retry-After: 2`, decimals tolerated) -> `now + seconds`;
//! * HTTP-date (`Retry-After: Wed, 21 Oct 2015 07:28:00 GMT`, IMF-fixdate,
//!   obsolete RFC 850 form or ANSI C `asctime()` form) -> the date's timestamp.
//!
//! Negative, non-finite or unparseable values yield `None`.

/// Parse a `Retry-After` header value into an absolute Unix cooldown timestamp.
pub fn parse_retry_after(value: Option<&str>, now: f64) -> Option<f64> {
    let raw = value?.trim();
    if raw.is_empty() {
        return None;
    }
    // Plain delay-seconds. Integer form is the HTTP standard; decimals are
    // accepted leniently because some providers emit them.
    if raw.bytes().all(|b| b.is_ascii_digit()) {
        let secs: u64 = raw.parse().ok()?;
        return Some(now + secs as f64);
    }
    if let Ok(secs) = raw.parse::<f64>() {
        if secs.is_finite() && secs >= 0.0 {
            return Some(now + secs);
        }
        return None;
    }
    parse_http_date(raw)
}

fn month_number(month: &str) -> Option<u32> {
    const MONTHS: [&str; 12] = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ];
    let lower = month.to_ascii_lowercase();
    MONTHS
        .iter()
        .position(|m| *m == lower)
        .map(|i| i as u32 + 1)
}

fn is_leap_year(year: i64) -> bool {
    (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
}

fn days_in_month(year: i64, month: u32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            if is_leap_year(year) {
                29
            } else {
                28
            }
        }
        _ => 0,
    }
}

/// Days since 1970-01-01 for a proleptic Gregorian civil date (Howard Hinnant's
/// algorithm; valid for all dates, including before the epoch).
fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = ((month + 9) % 12) as i64;
    let doy = (153 * mp + 2) / 5 + day as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

fn parse_hms(time: &str) -> Option<(i64, i64, i64)> {
    let mut parts = time.split(':');
    let h: i64 = parts.next()?.parse().ok()?;
    let m: i64 = parts.next()?.parse().ok()?;
    let s: i64 = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    if !(0..=23).contains(&h) || !(0..=59).contains(&m) || !(0..=60).contains(&s) {
        return None;
    }
    Some((h, m, s))
}

fn unix_from_parts(year: i64, month: u32, day: u32, time: &str) -> Option<f64> {
    if !(1..=days_in_month(year, month)).contains(&day) {
        return None;
    }
    let (h, m, s) = parse_hms(time)?;
    let days = days_from_civil(year, month, day);
    Some((days * 86_400 + h * 3_600 + m * 60 + s) as f64)
}

/// Parse the three HTTP-date formats permitted by RFC 9110:
/// `Sun, 06 Nov 1994 08:49:37 GMT`, `Sunday, 06-Nov-94 08:49:37 GMT` and
/// `Sun Nov  6 08:49:37 1994` (asctime, always GMT in HTTP).
fn parse_http_date(raw: &str) -> Option<f64> {
    let raw = raw.trim();
    if let Some((_weekday, rest)) = raw.split_once(',') {
        let rest = rest.trim();
        let tokens: Vec<&str> = rest.split_whitespace().collect();
        if tokens.len() == 5 {
            // IMF-fixdate: 06 Nov 1994 08:49:37 GMT
            let day: u32 = tokens[0].parse().ok()?;
            let month = month_number(tokens[1])?;
            let year: i64 = tokens[2].parse().ok()?;
            if tokens[2].len() != 4 {
                return None;
            }
            let tz = tokens[4].to_ascii_lowercase();
            if tz != "gmt" && tz != "utc" {
                return None;
            }
            return unix_from_parts(year, month, day, tokens[3]);
        }
        if tokens.len() == 3 && tokens[0].contains('-') {
            // RFC 850: 06-Nov-94 08:49:37 GMT
            let date: Vec<&str> = tokens[0].split('-').collect();
            if date.len() != 3 {
                return None;
            }
            let day: u32 = date[0].parse().ok()?;
            let month = month_number(date[1])?;
            let short_year: i64 = date[2].parse().ok()?;
            if date[2].len() != 2 || !(0..=99).contains(&short_year) {
                return None;
            }
            // RFC 9110: a two-digit year more than 50 years in the future is
            // interpreted as the most recent past year ending in those digits.
            let year = if short_year >= 70 {
                1900 + short_year
            } else {
                2000 + short_year
            };
            let tz = tokens[2].to_ascii_lowercase();
            if tz != "gmt" && tz != "utc" {
                return None;
            }
            return unix_from_parts(year, month, day, tokens[1]);
        }
        return None;
    }
    // asctime: Sun Nov  6 08:49:37 1994
    let tokens: Vec<&str> = raw.split_whitespace().collect();
    if tokens.len() == 5 {
        let month = month_number(tokens[1])?;
        let day: u32 = tokens[2].parse().ok()?;
        let year: i64 = tokens[4].parse().ok()?;
        if tokens[4].len() != 4 {
            return None;
        }
        return unix_from_parts(year, month, day, tokens[3]);
    }
    None
}
