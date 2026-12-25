//! "Type the words you see": what the brain wants to type must really be on one visible line, so nothing else
//! on the page can add keystrokes.

/// The words to send, with a trailing space when the line goes on.
pub fn find(words: &str, lines: &[String]) -> Option<String> {
    if words.chars().count() > 96 || words.chars().any(char::is_control) {
        return None;
    }
    let want: Vec<&str> = words.split_whitespace().collect();
    if !(2..=8).contains(&want.len()) {
        return None;
    }
    let mut hit = None;
    for l in lines {
        let have: Vec<&str> = l.split_whitespace().collect();
        if have.len() < want.len().max(3) { continue; }
        for i in 0..=have.len() - want.len() {
            if have[i..i + want.len()] == want[..] {
                // Two places would leave it unclear which one is meant.
                if hit.is_some() { return None; }
                let more = i + want.len() < have.len() || words.ends_with(' ');
                hit = Some(format!("{}{}", want.join(" "), if more { " " } else { "" }));
            }
        }
    }
    hit
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_words_on_one_line() {
        let l: Vec<String> = ["the quick brown fox jumps", "over a lazy dog", "Sign in"].map(String::from).into();
        assert_eq!(find("the quick brown", &l).as_deref(), Some("the quick brown "));
        assert_eq!(find("brown fox jumps", &l).as_deref(), Some("brown fox jumps"));
        for bad in ["jumps over", "Sign in", "the", "rm -rf now", "the quick\nbrown", ""] { assert_eq!(find(bad, &l), None, "{bad}"); }
        let twice: Vec<String> = ["red blue red blue".into()].into();
        assert_eq!(find("red blue", &twice), None);
    }
}
