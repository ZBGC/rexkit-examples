//! Lays out messages: a small part of Markdown, wrapped to a width.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

use rexkit_block::{widgets::wrap, Span, Style};
use std::ops::Range;

const CODE: &str = "#e0a050";

/// Splits Markdown into rows of at most `cells`. Handles headings, bullets, code, and bold.
pub(crate) fn markdown(text: &str, cells: usize) -> Vec<Vec<Span>> {
    let mut rows = Vec::new();
    let mut fenced = false;
    for line in text.lines() {
        if line.trim_start().starts_with("```") {
            fenced = !fenced;
            continue;
        }
        let (plain, styles) = if fenced {
            let code = line.replace('\t', "    ");
            let all = 0..code.len();
            (code, vec![(all, Style::plain().fg(CODE))])
        } else {
            inline(line)
        };
        for range in wrap(&plain, cells) {
            rows.push(slice(&plain, &styles, range));
        }
    }
    rows
}

/// Removes the marks from a line, and returns the styles they stood for.
fn inline(line: &str) -> (String, Vec<(Range<usize>, Style)>) {
    let mut plain = String::new();
    let mut styles = Vec::new();
    let heading = line.trim_start_matches('#');
    let is_heading = heading.len() < line.len() && heading.starts_with(' ');
    let mut rest = if is_heading {
        heading.trim_start()
    } else {
        line
    };
    let indent = rest.len() - rest.trim_start().len();
    if let Some(item) = rest[indent..]
        .strip_prefix("- ")
        .or_else(|| rest[indent..].strip_prefix("* "))
    {
        plain = format!("{}• ", &rest[..indent]);
        rest = item;
    }
    while !rest.is_empty() {
        let marked = [
            ("**", Style::plain().bold()),
            ("`", Style::plain().fg(CODE)),
        ]
        .into_iter()
        .find_map(|(mark, style)| {
            let (inside, after) = rest.strip_prefix(mark)?.split_once(mark)?;
            (!inside.is_empty()).then_some((inside, after, style))
        });
        if let Some((inside, after, style)) = marked {
            let start = plain.len();
            plain += inside;
            styles.push((start..plain.len(), style));
            rest = after;
        } else if let Some(ch) = rest.chars().next() {
            plain.push(ch);
            rest = &rest[ch.len_utf8()..];
        }
    }
    if is_heading {
        styles = vec![(0..plain.len(), Style::plain().bold())];
    }
    (plain, styles)
}

fn slice(plain: &str, styles: &[(Range<usize>, Style)], row: Range<usize>) -> Vec<Span> {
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

    fn texts(text: &str, cells: usize) -> Vec<Vec<String>> {
        let rows = markdown(text, cells).into_iter();
        rows.map(|row| row.into_iter().map(|span| span.text).collect())
            .collect()
    }

    #[test]
    fn styles_follow_text_across_rows() {
        assert_eq!(
            texts("Ran `bun test` **now ok**", 11),
            [vec!["Ran ", "bun"], vec!["test", " ", "now ok"]]
        );
        assert_eq!(texts("- a\n## Head", 20), [vec!["• a"], vec!["Head"]]);
        assert_eq!(texts("```rs\nlet `x`\n```", 20), [vec!["let `x`"]]);
        assert_eq!(texts("2 ** 3 and `", 20), [vec!["2 ** 3 and `"]]);
        assert_eq!(texts("a\n\nb", 20), [vec!["a"], vec![], vec!["b"]]);
    }
}
