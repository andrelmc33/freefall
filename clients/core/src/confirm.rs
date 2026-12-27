//! A confirmation asked in the terminal (`--confirm ask`).
//!
//! The brain asks before a line it will not run on its own (`confirm.request`).
//! A client without UI answers no at once, which ends the task. With
//! `--confirm ask` the question is shown in the terminal instead, and the
//! session goes on reading the brain socket, the user's Esc and the screen
//! while it is open: nothing here blocks.
//!
//! Only the user's own yes approves, and a yes is the two digits the question
//! shows, entered after it appeared. The digits are new for every question,
//! so nothing typed earlier can be a yes: not a `y` left in the console's
//! line, not an Enter meant for something else, not keys that landed in this
//! window when it came to the front. Everything else is a no: any other line,
//! Enter alone, end of input, no terminal, no answer before the brain's own
//! wait ends, Esc twice, and the task ending first. There is no setting that
//! approves without being asked.

use std::io::{BufRead, IsTerminal, Write};
use std::sync::atomic::{AtomicU32, Ordering};
use std::sync::mpsc::{Receiver, TryRecvError, channel};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// Where a confirmation is shown and answered.
pub trait ConfirmUi {
    /// Show the question for `summary`, open for `seconds`; entering `code`
    /// allows it. False when no one can answer; the caller then answers no
    /// at once.
    fn ask(&mut self, summary: &str, code: &str, seconds: u64) -> bool;
    /// The answer to the open question: None while there is none yet,
    /// `Some(None)` when input ended, else the line entered.
    fn answer(&mut self) -> Option<Option<String>>;
    /// Say how the question ended.
    fn note(&mut self, line: &str);
}

/// A line entered this soon after the question appeared was typed before it
/// could be read: it is not an answer.
pub const SETTLE: Duration = Duration::from_millis(300);

/// The typed text shown in full up to this many characters; a longer one
/// shows its two ends. What follows the text (the element it goes to, the
/// reason for asking, held keys) is always shown whole.
const TEXT_SHOWN: usize = 400;
const TEXT_HEAD: usize = 240;
const TEXT_TAIL: usize = 120;

/// The two digits that allow one question, never those of the question
/// before (`previous`). They only have to differ from what a person would
/// type for another reason, so the clock and a counter are enough: no one is
/// guessing them, and no command runs while a question is open.
pub fn new_code(previous: &str) -> String {
    static ASKED: AtomicU32 = AtomicU32::new(0);
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.subsec_nanos());
    let n = (nanos / 1000).wrapping_add(ASKED.fetch_add(1, Ordering::Relaxed).wrapping_mul(37)) % 90;
    let code = (10 + n).to_string();
    if code == previous {
        (10 + (n + 1) % 90).to_string()
    } else {
        code
    }
}

/// Only the question's own digits approve.
pub fn approves(line: &str, code: &str) -> bool {
    !code.is_empty() && line.trim() == code
}

const QUOTES: [(char, char); 5] = [('"', '"'), ('\'', '\''), ('“', '”'), ('‘', '’'), ('`', '`')];

/// The typed text of a `type "..."`, `type #N "..."` or `write "..."`
/// summary, in every form the brain's parser takes (`type: "..."`,
/// `type"..."`, no quotes): where it starts and ends, and whether quotes
/// surround it. The brain writes the line first and what it knows about it
/// after, each in brackets: `type "text" (field "Name") (always asks: ...)`.
/// The text ends at its first quote that a ` (` or the end follows and no
/// backslash escapes, so a quote inside the text does not end it early and
/// a quoted element name after it is never taken for part of it. Without
/// such a quote it ends where the brackets start.
fn typed_text(chars: &[char]) -> Option<(usize, usize, bool)> {
    let word: String = chars.iter().take_while(|c| c.is_ascii_alphabetic()).collect();
    if !matches!(word.to_ascii_lowercase().as_str(), "type" | "write") {
        return None;
    }
    let mut i = word.len();
    let skip_spaces = |i: &mut usize| {
        while chars.get(*i) == Some(&' ') {
            *i += 1;
        }
    };
    skip_spaces(&mut i);
    if chars.get(i) == Some(&'#') {
        i += 1;
        while chars.get(i).is_some_and(char::is_ascii_digit) {
            i += 1;
        }
        skip_spaces(&mut i);
    }
    if chars.get(i) == Some(&':') {
        i += 1;
        skip_spaces(&mut i);
    }
    let brackets = |j: usize| chars.get(j) == Some(&' ') && chars.get(j + 1) == Some(&'(');
    let to_brackets = |from: usize| (from..chars.len()).find(|&j| brackets(j)).unwrap_or(chars.len());
    let Some(close) = QUOTES.iter().find(|q| Some(&q.0) == chars.get(i)).map(|q| q.1) else {
        return Some((i, to_brackets(i), false));
    };
    let start = i + 1;
    let mut j = start;
    while j < chars.len() {
        if chars[j] == '\\' {
            j += 2;
            continue;
        }
        if chars[j] == close && (j + 1 == chars.len() || brackets(j + 1)) {
            return Some((start, j, true));
        }
        j += 1;
    }
    Some((start, to_brackets(start), false))
}

/// `s` without what stands in double quotes: element and dialog names are
/// the app's words, and they do not decide what is hidden from the user.
fn outside_quotes(s: &[char]) -> String {
    let mut out = String::new();
    let mut quoted = false;
    let mut i = 0;
    while i < s.len() {
        match s[i] {
            '\\' if quoted => i += 1,
            '"' => quoted = !quoted,
            c if !quoted => out.push(c),
            _ => {}
        }
        i += 1;
    }
    out
}

/// Characters that would drive or reorder the terminal: controls (an escape
/// sequence), and the invisible format characters that reverse or hide text
/// (bidi overrides and isolates, zero-width marks, line separators).
fn unprintable(c: char) -> bool {
    c.is_control()
        || matches!(
            c,
            '\u{61c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{2069}' | '\u{feff}'
        )
}

/// The summary as it is shown. It holds text from the model and from the app
/// on screen, so characters that drive the terminal become spaces. The user
/// sees what they are asked to allow: the typed text, the element and the
/// reason. The text is shown as its length, as in the session log, only when
/// the brain says it goes to a password field or to a field it could not
/// read or name (an element's role, or the reason; the element and the
/// reason stay). Words in the typed text or in an element's name never
/// decide that. "The focused element is unknown" does not hide it either:
/// that is the everyday question in Background mode, and a yes to a text
/// nobody can see would be worth little.
pub fn shown(summary: &str) -> String {
    let chars: Vec<char> = summary.chars().map(|c| if unprintable(c) { ' ' } else { c }).collect();
    let text_of = |range: &[char]| range.iter().collect::<String>();
    let Some((start, end, quoted)) = typed_text(&chars) else {
        return text_of(&chars).split_whitespace().collect::<Vec<_>>().join(" ");
    };
    let text = &chars[start..end];
    let after = text_of(&chars[end..]);
    let quote = usize::from(quoted);
    let said = outside_quotes(&chars[(end + quote).min(chars.len())..]).to_lowercase();
    let secret = [
        "password",
        "passcode",
        "credential",
        "secret",
        "secure",
        "could not be read",
        "cannot name",
    ]
    .iter()
    .any(|word| said.contains(word));
    let n = text.len();
    if secret {
        // The quotes go with the text: nothing of it is left to count.
        let rest = text_of(&chars[(end + quote).min(chars.len())..]);
        let s = if n == 1 { "" } else { "s" };
        return format!(
            "{}[typed {n} char{s}, not shown]{rest}",
            text_of(&chars[..start - quote])
        );
    }
    let body = if n > TEXT_SHOWN {
        format!(
            "{} [... {} more characters ...] {}",
            text_of(&text[..TEXT_HEAD]),
            n - TEXT_HEAD - TEXT_TAIL,
            text_of(&text[n - TEXT_TAIL..])
        )
    } else {
        text_of(text)
    };
    format!("{}{body}{after}", text_of(&chars[..start]))
}

/// The question as printed: whole lines, so a wrapper that reads this
/// program's output line by line (the Windows launcher) shows all of it.
pub fn question(summary: &str, code: &str, seconds: u64) -> String {
    format!(
        "\nFreefall asks before it goes on: {}\nType {code} and Enter to allow it; anything else refuses and stops the task. \
         No answer in {seconds} s refuses. Esc twice stops everything.\n",
        shown(summary)
    )
}

/// Lines as they are entered, each with the moment it arrived; None is the
/// end of input.
type Lines = Receiver<(Instant, Option<String>)>;

/// The question on stderr, the answer from stdin.
pub struct TerminalConfirm {
    /// The reader thread's lines. One thread for the whole run, started with
    /// the first question: a thread per question would leave one waiting in
    /// `read_line` after a timeout, and it would take the next answer.
    lines: Option<Lines>,
    asked: Instant,
    ended: bool,
}

/// The terminal, or None when stdin is not one (a pipe, a menu entry): then
/// no one can answer and every confirmation is refused.
pub fn terminal() -> Option<Box<dyn ConfirmUi>> {
    std::io::stdin().is_terminal().then(|| {
        Box::new(TerminalConfirm {
            lines: None,
            asked: Instant::now(),
            ended: false,
        }) as Box<dyn ConfirmUi>
    })
}

fn read_lines() -> Option<Lines> {
    let (tx, rx) = channel();
    std::thread::Builder::new()
        .name("confirm-answer".into())
        .spawn(move || {
            loop {
                let mut line = String::new();
                let read = match std::io::stdin().lock().read_line(&mut line) {
                    Ok(0) | Err(_) => None,
                    Ok(_) => Some(line),
                };
                let ended = read.is_none();
                if tx.send((Instant::now(), read)).is_err() || ended {
                    return;
                }
            }
        })
        .ok()?;
    Some(rx)
}

/// The next line of `lines` that counts as an answer to the question shown at
/// `asked`. `Err` when input ended.
fn next_answer(lines: &Lines, asked: Instant) -> Result<Option<String>, ()> {
    loop {
        match lines.try_recv() {
            Ok((at, Some(line))) if at >= asked + SETTLE => return Ok(Some(line)),
            Ok((_, Some(_))) => {} // entered before the question could be read
            Ok((_, None)) | Err(TryRecvError::Disconnected) => return Err(()),
            Err(TryRecvError::Empty) => return Ok(None),
        }
    }
}

impl ConfirmUi for TerminalConfirm {
    fn ask(&mut self, summary: &str, code: &str, seconds: u64) -> bool {
        if self.ended {
            return false;
        }
        if self.lines.is_none() {
            self.lines = read_lines();
        }
        let Some(lines) = &self.lines else {
            return false;
        };
        // What was entered since the last question answers nothing.
        loop {
            match lines.try_recv() {
                Ok((_, Some(_))) => {}
                Ok((_, None)) | Err(TryRecvError::Disconnected) => {
                    self.ended = true;
                    return false;
                }
                Err(TryRecvError::Empty) => break,
            }
        }
        eprint!("{}", question(summary, code, seconds));
        let _ = std::io::stderr().flush();
        self.asked = Instant::now();
        true
    }

    fn answer(&mut self) -> Option<Option<String>> {
        let Some(lines) = &self.lines else {
            return Some(None);
        };
        match next_answer(lines, self.asked) {
            Ok(line) => line.map(Some),
            Err(()) => {
                self.ended = true;
                Some(None)
            }
        }
    }

    fn note(&mut self, line: &str) {
        eprintln!("{line}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_questions_own_digits_approve() {
        for line in ["47\n", "47\r\n", " 47 \n", "47"] {
            assert!(approves(line, "47"), "{line:?}");
        }
        // What a person types for another reason, or typed for the question before.
        for line in [
            "", "\n", "y", "yes", "Y\n", "n", "ok", "sim", "4", "74", "470", "047", "47 y", "y47", "46",
        ] {
            assert!(!approves(line, "47"), "{line:?}");
        }
        assert!(!approves("", ""), "a question without digits is never allowed");
        assert!(!approves("\n", ""));
    }

    #[test]
    fn every_question_gets_two_digits_of_its_own() {
        let mut codes: Vec<String> = Vec::new();
        for _ in 0..500 {
            let code = new_code(codes.last().map_or("", String::as_str));
            codes.push(code);
        }
        for previous in 10..100 {
            let previous = previous.to_string();
            assert!((0..200).all(|_| new_code(&previous) != previous));
        }
        for code in &codes {
            assert!(
                code.len() == 2 && code.chars().all(|c| c.is_ascii_digit()) && !code.starts_with('0'),
                "{code}"
            );
        }
        assert!(codes.windows(2).all(|pair| pair[0] != pair[1]), "{codes:?}");
    }

    #[test]
    fn a_password_is_shown_as_its_length_and_the_field_and_reason_stay() {
        assert_eq!(
            shown("type #3 \"hunter2\" (securetextfield \"Password\") (always asks: credentials)"),
            "type #3 [typed 7 chars, not shown] (securetextfield \"Password\") (always asks: credentials)"
        );
        assert_eq!(
            shown("type \"hunter2\" (the focused element could not be read)"),
            "type [typed 7 chars, not shown] (the focused element could not be read)"
        );
        // A quote inside the secret does not end it early, curly quotes and none at all work too.
        let quoted = shown("type \"hun\"ter2\" (always asks: a password field)");
        assert_eq!(
            quoted,
            "type [typed 8 chars, not shown] (always asks: a password field)"
        );
        let curly = shown("type “hunter2” (always asks: a password field)");
        assert_eq!(curly, "type [typed 7 chars, not shown] (always asks: a password field)");
        let bare = shown("type hunter2 (always asks: a password field)");
        assert_eq!(bare, "type [typed 7 chars, not shown] (always asks: a password field)");
        let open = shown("type \"hunter2 (always asks: a password field)");
        assert!(!open.contains("hunter2"), "{open}");
        // Every form of the line the brain's parser takes.
        for line in [
            "type: \"hunter2\"",
            "type:\"hunter2\"",
            "type\"hunter2\"",
            "TYPE \"hunter2\"",
            "write: \"hunter2\"",
            "type #3: \"hunter2\"",
            "type 'hunter2'",
            "type `hunter2`",
            "type: hunter2",
        ] {
            for reason in [
                "(always asks: credentials: the focused field is a password field, or could not be read)",
                "(securetextfield \"Login\")",
                "(always asks: the text moves focus with Tab or Escape and goes on typing into a field the gate cannot name)",
            ] {
                let asked = shown(&format!("{line} {reason}"));
                assert!(!asked.contains("hunter2") && asked.ends_with(reason), "{asked}");
            }
        }
        // An element name with quotes and brackets of its own is not the text's end.
        let named = shown(
            "type #3 \"hunter2\" (field \"Sign \\\"in\\\" (now)\") (always asks: credentials: field \"Sign \\\"in\\\" (now)\")",
        );
        assert_eq!(
            named,
            "type #3 [typed 7 chars, not shown] (field \"Sign \\\"in\\\" (now)\") (always asks: credentials: field \"Sign \\\"in\\\" (now)\")"
        );
        // Nothing to hide, nothing to trip over.
        for odd in [
            "type",
            "type ",
            "type #",
            "type #3",
            "type \"",
            "write: ",
            "type \"\" (password)",
        ] {
            let _ = shown(odd);
        }
    }

    #[test]
    fn what_the_user_allows_is_shown_whole_whatever_words_it_holds() {
        // An amount, the field and the charge are what the user must check.
        let payment =
            "type #4 \"9999\" (field \"Amount\") (always asks: payment: field \"Amount\" under \"Total $9,999\")";
        assert_eq!(shown(payment), payment);
        // Words in the typed text or an element name do not hide anything.
        let words = "type \"please discard the old password card\" (the focused element is unknown)";
        assert_eq!(shown(words), words);
        let press = "press #2 (button \"Reset password\" in dialog \"Secure area\")";
        assert_eq!(shown(press), press);
        // The app's name for a field does not hide what goes into it.
        let named = "type #4 \"9999\" (field \"Client secret\") (always asks: payment: field \"Client secret\" under \"Password plan\")";
        assert_eq!(shown(named), named);
        for n in [TEXT_SHOWN - 1, TEXT_SHOWN, TEXT_SHOWN + 1] {
            let text = "b".repeat(n);
            let asked = shown(&format!("type \"{text}\" (the focused element is unknown)"));
            assert_eq!(asked.contains(&text), n <= TEXT_SHOWN, "{n}");
            assert!(asked.ends_with("\" (the focused element is unknown)"), "{n}");
        }
        // A long text keeps both ends, and what follows it is never cut.
        let long = format!(
            "type \"{}THE END\" (field \"To: all-staff\") (always asks: a second send) (held: ctrl)",
            "a".repeat(900)
        );
        let asked = shown(&long);
        assert!(
            asked.starts_with("type \"aaaa") && asked.contains("more characters"),
            "{asked}"
        );
        assert!(asked.ends_with("THE END\" (field \"To: all-staff\") (always asks: a second send) (held: ctrl)"));
        let no_type = format!("press return ({})", "x".repeat(2000));
        assert_eq!(shown(&no_type), no_type);
        assert_eq!(shown("typewriter \"x\" (password)"), "typewriter \"x\" (password)");
    }

    #[test]
    fn characters_that_drive_or_reorder_the_terminal_are_dropped() {
        let escaped = shown("press return\u{1b}[2J\u{7}\r\n(send)");
        assert!(!escaped.chars().any(char::is_control), "{escaped:?}");
        assert!(escaped.starts_with("press return") && escaped.ends_with("(send)"));
        let bidi = shown("press #2 (button \"\u{202e}lla eteleD\u{202c}\u{200b}\u{2066}\u{feff}\")");
        assert!(!bidi.chars().any(unprintable), "{bidi:?}");
        let typed = shown("type \"a\u{1b}[31mb\u{202e}c\" (the focused element is unknown)");
        assert!(!typed.chars().any(unprintable), "{typed:?}");
        let asked = question("press return (send)", "47", 59);
        assert!(asked.contains("press return (send)") && asked.contains("59 s"));
        assert!(
            asked.contains("Type 47 and Enter") && asked.ends_with('\n'),
            "whole lines only"
        );
    }

    #[test]
    fn a_line_entered_before_the_question_could_be_read_is_not_an_answer() {
        let (tx, rx) = channel();
        let asked = Instant::now();
        // Type-ahead: it arrives the moment the question is shown.
        tx.send((asked, Some("47\n".to_string()))).unwrap();
        tx.send((asked + SETTLE / 2, Some("47\n".to_string()))).unwrap();
        assert_eq!(next_answer(&rx, asked), Ok(None));
        tx.send((asked + SETTLE, Some("47\n".to_string()))).unwrap();
        assert_eq!(next_answer(&rx, asked), Ok(Some("47\n".to_string())));
        // End of input, or a reader that is gone, is never a yes.
        tx.send((asked + SETTLE * 2, None)).unwrap();
        assert_eq!(next_answer(&rx, asked), Err(()));
        drop(tx);
        assert_eq!(next_answer(&rx, asked), Err(()));
    }
}
