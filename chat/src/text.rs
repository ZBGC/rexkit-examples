//! Lays out messages: a small part of Markdown, with colored code, changes and tables, wrapped to a
//! width.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use rexkit_block::{
    widgets::{width, wrap},
    Span, Style,
};
use std::{fmt::Write as _, iter::Peekable, ops::Range, str::Lines};

const CODE: &str = "#e0a050";
const BLUE: &str = "#7aa2f7";
const GREEN: &str = "#8fc97a";
const RED: &str = "#e0605a";
const PURPLE: &str = "#bb9af7";

type Row = Vec<Span>;
type Styles = Vec<(Range<usize>, Style)>;

fn color(color: &str) -> Style {
    Style::plain().fg(color)
}

/// Makes text safe to draw. What a terminal would hide or obey shows as its code, so that nobody
/// allows something they can't see.
pub(crate) fn visible(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '\n' => out.push(ch),
            '\t' => out += "    ",
            '\r' => {}
            '\u{200b}'..='\u{200f}'
            | '\u{2028}'..='\u{202e}'
            | '\u{2060}'..='\u{2069}'
            | '\u{feff}'
            | '\u{e0000}'..='\u{e007f}' => out.extend(ch.escape_unicode()),
            _ if ch.is_control() => out.extend(ch.escape_unicode()),
            _ => out.push(ch),
        }
    }
    out
}

/// Splits Markdown into rows of at most `cells`.
pub(crate) fn markdown(text: &str, cells: usize) -> Vec<Row> {
    let text = visible(text);
    let mut rows = Vec::new();
    let mut lines = text.lines().peekable();
    while let Some(line) = lines.next() {
        let start = line.trim_start();
        if let Some(language) = start.strip_prefix("```") {
            let block: Vec<&str> = lines
                .by_ref()
                .take_while(|line| !line.trim_start().starts_with("```"))
                .collect();
            let (edge, room) = if cells > 8 {
                ("▏ ", cells - 2)
            } else {
                ("", cells)
            };
            for mut row in code(&block.join("\n"), language.trim(), room) {
                row.insert(0, Span::styled(edge, Style::plain().dim()));
                rows.push(row);
            }
        } else if start.starts_with('|') && lines.peek().is_some_and(|next| is_ruler(next)) {
            rows.extend(table(line, &mut lines, cells));
        } else if let (Some(quote), true) = (start.strip_prefix('>'), cells > 8) {
            let (plain, styles) = inline(quote.trim_start());
            for range in wrap(&plain, cells - 2) {
                let mut row = slice(&plain, &styles, range);
                row.insert(0, Span::styled("▎ ", color(BLUE)));
                rows.push(row);
            }
        } else if matches!(start.trim_end(), "---" | "***" | "___") {
            rows.push(vec![Span::styled("─".repeat(cells), Style::plain().dim())]);
        } else {
            rows.extend(paragraph(line, cells));
        }
    }
    rows
}

/// A line of text, a heading, or an item of a list. An item's later rows line up with its first.
fn paragraph(line: &str, cells: usize) -> Vec<Row> {
    let heading = line.trim_start_matches('#');
    if heading.len() < line.len() && heading.starts_with(' ') {
        let (plain, _) = inline(heading.trim_start());
        let styles = vec![(0..plain.len(), color(BLUE).bold())];
        let rows = wrap(&plain, cells).into_iter();
        return rows.map(|range| slice(&plain, &styles, range)).collect();
    }
    let indent = line.len() - line.trim_start().len();
    let item = &line[indent..];
    let digits = item.bytes().take_while(u8::is_ascii_digit).count();
    let (mark, rest) = if item.starts_with("- ") || item.starts_with("* ") {
        ("•".to_owned(), &item[2..])
    } else if digits > 0 && item[digits..].starts_with(". ") {
        (item[..=digits].to_owned(), &item[digits + 2..])
    } else {
        (String::new(), line)
    };
    let (rest, mark) = match rest.get(..4) {
        Some("[ ] ") if !mark.is_empty() => (&rest[4..], "☐".to_owned()),
        Some("[x] " | "[X] ") if !mark.is_empty() => (&rest[4..], "☑".to_owned()),
        _ => (rest, mark),
    };
    let mut hang = if mark.is_empty() {
        0
    } else {
        indent + width(&mark) + 1
    };
    if hang + 4 > cells {
        hang = 0;
    }
    let (plain, styles) = inline(rest);
    let mut rows = Vec::new();
    for (i, range) in wrap(&plain, cells - hang).into_iter().enumerate() {
        let mut row = slice(&plain, &styles, range);
        if hang > 0 {
            let first = format!("{}{mark} ", " ".repeat(indent));
            let start = if i == 0 { first } else { " ".repeat(hang) };
            row.insert(0, Span::styled(start, color(BLUE)));
        }
        rows.push(row);
    }
    rows
}

/// Removes the marks from a line, and returns the styles they stood for.
fn inline(line: &str) -> (String, Styles) {
    let mut plain = String::new();
    let mut styles = Vec::new();
    let mut rest = line;
    while let Some(ch) = rest.chars().next() {
        let marked = [
            ("**", Style::plain().bold()),
            ("`", color(CODE)),
            ("~~", Style::plain().dim()),
            ("*", Style::plain().italic()),
        ]
        .into_iter()
        .find_map(|(mark, style)| {
            let (inside, after) = rest.strip_prefix(mark)?.split_once(mark)?;
            // `2 * 3 * 4` isn't italic.
            let tight = !inside.starts_with(' ') && !inside.ends_with(' ');
            (!inside.is_empty() && (tight || mark == "`")).then_some((inside, after, style))
        });
        let address = rest.strip_prefix('[').and_then(|rest| {
            let (name, after) = rest.split_once("](")?;
            let (address, after) = after.split_once(')')?;
            (!name.contains(['[', ']'])).then_some((name, address, after))
        });
        let start = plain.len();
        if let Some((inside, after, style)) = marked {
            plain += inside;
            styles.push((start..plain.len(), style));
            rest = after;
        } else if let Some((name, address, after)) = address {
            plain += name;
            styles.push((start..plain.len(), color(BLUE).underline()));
            if name != address {
                let start = plain.len();
                let _ = write!(plain, " ({address})");
                styles.push((start..plain.len(), Style::plain().dim()));
            }
            rest = after;
        } else {
            plain.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }
    (plain, styles)
}

fn is_ruler(line: &str) -> bool {
    let line = line.trim();
    line.contains('-') && line.contains('|') && line.chars().all(|ch| "|-: ".contains(ch))
}

fn cells_of(line: &str) -> Vec<(String, Styles)> {
    let line = line.trim().trim_start_matches('|');
    let line = line.strip_suffix('|').unwrap_or(line);
    line.split('|').map(|cell| inline(cell.trim())).collect()
}

/// Lines up a table, and wraps the text in its cells if it's too wide.
fn table(head: &str, lines: &mut Peekable<Lines<'_>>, cells: usize) -> Vec<Row> {
    let mut content = vec![cells_of(head)];
    lines.next();
    while let Some(line) = lines.next_if(|line| line.trim_start().starts_with('|')) {
        content.push(cells_of(line));
    }
    let columns = content.iter().map(Vec::len).max().unwrap_or(1);
    let mut sizes = vec![1; columns];
    for row in &content {
        for (size, (plain, _)) in sizes.iter_mut().zip(row) {
            *size = width(plain).max(*size);
        }
    }
    let gaps = 3 * (columns - 1);
    if columns * 4 + gaps > cells {
        // Too narrow for columns.
        let rows = content.into_iter().flat_map(|row| {
            let texts: Vec<String> = row.into_iter().map(|(plain, _)| plain).collect();
            paragraph(&texts.join(" · "), cells)
        });
        return rows.collect();
    }
    while sizes.iter().sum::<usize>() + gaps > cells {
        if let Some(widest) = sizes.iter_mut().max() {
            *widest -= 1;
        }
    }
    let dim = Style::plain().dim();
    let mut rows = Vec::new();
    for (at, row) in content.iter().enumerate() {
        let empty = (String::new(), Vec::new());
        let row: Vec<_> = (0..columns).map(|i| row.get(i).unwrap_or(&empty)).collect();
        let parts: Vec<Vec<Range<usize>>> = row
            .iter()
            .zip(&sizes)
            .map(|((plain, _), size)| wrap(plain, *size))
            .collect();
        for line in 0..parts.iter().map(Vec::len).max().unwrap_or(0) {
            let mut spans = Vec::new();
            for (i, ((plain, styles), size)) in row.iter().zip(&sizes).enumerate() {
                if i > 0 {
                    spans.push(Span::styled(" │ ", dim.clone()));
                }
                let range = parts[i].get(line).cloned().unwrap_or(0..0);
                let pad = size.saturating_sub(width(&plain[range.clone()]));
                if at == 0 {
                    spans.push(Span::styled(&plain[range], Style::plain().bold()));
                } else {
                    spans.extend(slice(plain, styles, range));
                }
                spans.push(Span::raw(" ".repeat(pad)));
            }
            rows.push(spans);
        }
        if at == 0 {
            let line: Vec<String> = sizes.iter().map(|size| "─".repeat(*size)).collect();
            rows.push(vec![Span::styled(line.join("─┼─"), dim.clone())]);
        }
    }
    rows
}

/// Colors code, and wraps it to `cells`. The languages `diff` and `patch` show changes.
pub(crate) fn code(text: &str, language: &str, cells: usize) -> Vec<Row> {
    let text = visible(text);
    let language = language.split([' ', ',', '{']).next().unwrap_or_default();
    let mut rows = Vec::new();
    for line in text.lines() {
        let styles = match language {
            "diff" | "patch" => {
                let style = match line.bytes().next() {
                    Some(b'+') => color(GREEN),
                    Some(b'-') => color(RED),
                    Some(b'@') => color(BLUE),
                    _ => Style::plain(),
                };
                vec![(0..line.len(), style)]
            }
            "" | "text" | "txt" => vec![(0..line.len(), color(CODE))],
            _ => tokens(line, language),
        };
        for range in wrap(line, cells) {
            rows.push(slice(line, &styles, range));
        }
    }
    rows
}

/// The words that most languages use. A few more colored words do no harm.
const KEYWORDS: &str = " as async await break case catch class const continue crate def default do \
     done elif else enum export extends false fi finally fn for from func function if impl import in \
     interface is lambda let local loop match mod move mut new nil none None not null or and package \
     pass private protected pub public raise ref return select self Self static struct super switch \
     then this throw trait true True False try type typeof undefined unsafe use var void where while \
     with yield ";

/// Finds comments, strings, numbers, keywords, and calls in a line, for any language.
fn tokens(line: &str, language: &str) -> Styles {
    let comment = match language {
        "py" | "python" | "sh" | "bash" | "zsh" | "shell" | "console" | "rb" | "ruby" | "yaml"
        | "yml" | "toml" | "make" | "dockerfile" => "#",
        "lua" | "sql" | "haskell" | "hs" => "--",
        "json" => "\0",
        _ => "//",
    };
    let mut styles = Vec::new();
    let mut at = 0;
    let mut before = ' ';
    while let Some(ch) = line[at..].chars().next() {
        let rest = &line[at..];
        let word = rest
            .find(|ch: char| !ch.is_alphanumeric() && ch != '_')
            .unwrap_or(rest.len());
        let (length, style) = if rest.starts_with(comment) && (before == ' ' || comment == "//") {
            (rest.len(), Some(Style::plain().dim().italic()))
        } else if let ('"' | '\'' | '`', Some(length)) = (ch, string(rest, ch, language)) {
            (length, Some(color(GREEN)))
        } else if word == 0 {
            (ch.len_utf8(), None)
        } else if ch.is_ascii_digit() {
            (word, Some(color(CODE)))
        } else if KEYWORDS.contains(&format!(" {} ", &rest[..word])) {
            (word, Some(color(PURPLE)))
        } else if rest[word..].starts_with(['(', '!']) && !rest[word..].starts_with("!=") {
            (word, Some(color(BLUE)))
        } else {
            (word, None)
        };
        if let Some(style) = style {
            styles.push((at..at + length, style));
        }
        at += length;
        before = line[..at].chars().next_back().unwrap_or(' ');
    }
    styles
}

/// The length of the string that starts `text`, if it ends in this line.
fn string(text: &str, quote: char, language: &str) -> Option<usize> {
    let mut escaped = false;
    for (at, ch) in text.char_indices().skip(1) {
        // In Rust, `'a` is a lifetime.
        if quote == '\'' && matches!(language, "rs" | "rust") && at > 1 && ch != quote && !escaped {
            return None;
        }
        if ch == quote && !escaped {
            return Some(at + 1);
        }
        escaped = ch == '\\' && !escaped;
    }
    None
}

fn slice(plain: &str, styles: &[(Range<usize>, Style)], row: Range<usize>) -> Row {
    let mut spans = Vec::new();
    let mut at = row.start;
    for (range, style) in styles {
        let (start, end) = (range.start.max(at), range.end.min(row.end));
        if start < end {
            if at < start {
                spans.push(Span::raw(&plain[at..start]));
            }
            spans.push(Span::styled(&plain[start..end], style.clone()));
            at = end;
        }
    }
    if at < row.end {
        spans.push(Span::raw(&plain[at..row.end]));
    }
    spans
}

#[cfg(test)]
mod tests {
    use super::*;

    fn texts(text: &str, cells: usize) -> Vec<String> {
        let rows = markdown(text, cells).into_iter();
        rows.map(|row| row.into_iter().map(|span| span.text).collect())
            .collect()
    }

    /// The parts of a line of code that have the color.
    fn colored(line: &str, language: &str, wanted: &str) -> Vec<String> {
        let row = code(line, language, 200).remove(0).into_iter();
        row.filter(|span| span.style.as_ref().and_then(|s| s.fg.as_deref()) == Some(wanted))
            .map(|span| span.text)
            .collect()
    }

    #[test]
    fn text_wraps_with_its_marks_removed() {
        assert_eq!(
            texts("Ran `bun test` **now ok**", 11),
            ["Ran bun", "test now ok"]
        );
        assert_eq!(texts("- one two\n## Head", 7), ["• one", "  two", "Head"]);
        assert_eq!(texts("10. a b\n- [x] c", 20), ["10. a b", "☑ c"]);
        assert_eq!(texts("2 ** 3 and ` * 2 * 3", 30), ["2 ** 3 and ` * 2 * 3"]);
        assert_eq!(texts("a\n\nb", 20), ["a", "", "b"]);
        assert_eq!(texts("> a\n[x](http://y)", 20), ["▎ a", "x (http://y)"]);
        assert_eq!(texts("```rs\nlet `x`\n```\nb", 20), ["▏ let `x`", "b"]);
        assert_eq!(texts("```\nnever closed", 20), ["▏ never closed"]);
    }

    #[test]
    fn tables_line_up() {
        let table = "| a | long |\n|---|:--:|\n| `bc` | d |\nend";
        assert_eq!(
            texts(table, 30),
            ["a  │ long", "───┼─────", "bc │ d   ", "end"]
        );
        for cells in 1..40 {
            for row in texts(table, cells) {
                assert!(width(&row) <= cells, "{row:?} in {cells}");
            }
        }
    }

    #[test]
    fn code_has_colors() {
        let line = r#"let x: &'a str = f("a \" b"); // let"#;
        assert_eq!(colored(line, "rust", PURPLE), ["let"]);
        assert_eq!(colored(line, "rust", GREEN), [r#""a \" b""#]);
        assert_eq!(colored(line, "rust", BLUE), ["f"]);
        assert_eq!(colored("+new", "diff", GREEN), ["+new"]);
        assert_eq!(colored("echo 'a' # b", "sh", GREEN), ["'a'"]);
    }

    #[test]
    fn hidden_characters_show() {
        assert_eq!(
            visible("rm\u{202e} \u{1b}[8m\tx"),
            "rm\\u{202e} \\u{1b}[8m    x"
        );
    }
}
