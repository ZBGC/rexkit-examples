//! Reads `git diff` output into rows to show.

// `pub` alone fails another lint, `unreachable_pub`.
#![allow(clippy::redundant_pub_crate)]

/// One row of a diff.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Row {
    File {
        path: String,
        added: usize,
        removed: usize,
    },
    /// Start of a changed part, with the function it is in.
    Hunk(String),
    /// A line that is the same on both sides, with its number.
    Same(usize, String),
    Added(usize, String),
    /// A removed line, with its old number.
    Removed(usize, String),
    Note(String),
}

pub(crate) fn parse(diff: &str) -> Vec<Row> {
    let mut rows = Vec::new();
    let mut file = None;
    let (mut old, mut new) = (0, 0);
    // How many lines the current hunk still has on each side. Within a hunk, a line that starts
    // with "---" is a removed line and not a header.
    let (mut old_left, mut new_left) = (0, 0);
    for line in diff.split('\n') {
        if old_left > 0 || new_left > 0 {
            let text = line
                .get(1..)
                .unwrap_or("")
                .trim_end_matches('\r')
                .to_owned();
            let count = |file: Option<usize>, rows: &mut Vec<Row>, add: usize, remove: usize| {
                if let Some(Row::File { added, removed, .. }) = file.and_then(|i| rows.get_mut(i)) {
                    *added += add;
                    *removed += remove;
                }
            };
            match line.as_bytes().first() {
                Some(b'+') => {
                    rows.push(Row::Added(new, text));
                    count(file, &mut rows, 1, 0);
                    new += 1;
                    new_left -= 1;
                }
                Some(b'-') => {
                    rows.push(Row::Removed(old, text));
                    count(file, &mut rows, 0, 1);
                    old += 1;
                    old_left -= 1;
                }
                Some(b'\\') => {}
                _ => {
                    rows.push(Row::Same(new, text));
                    old += 1;
                    new += 1;
                    old_left = usize::saturating_sub(old_left, 1);
                    new_left = usize::saturating_sub(new_left, 1);
                }
            }
        } else if let Some(paths) = line.strip_prefix("diff --git a/") {
            // Without renames both paths are the same, so each is half of "PATH b/PATH".
            let path = paths.get(..(paths.len().saturating_sub(3)) / 2);
            file = Some(rows.len());
            rows.push(Row::File {
                path: path.unwrap_or(paths).to_owned(),
                added: 0,
                removed: 0,
            });
        } else if let Some((ranges, context)) = line
            .strip_prefix("@@ -")
            .and_then(|rest| rest.split_once(" @@"))
        {
            let mut sides = ranges.split(" +").map(|side| {
                let (start, count) = side.split_once(',').unwrap_or((side, "1"));
                (start.parse().unwrap_or(0), count.parse().unwrap_or(0))
            });
            (old, old_left) = sides.next().unwrap_or_default();
            (new, new_left) = sides.next().unwrap_or_default();
            rows.push(Row::Hunk(context.trim().to_owned()));
        } else if line.starts_with("Binary files") {
            rows.push(Row::Note("binary file".to_owned()));
        } else if line.starts_with("new file") {
            rows.push(Row::Note("new file".to_owned()));
        } else if line.starts_with("deleted file") {
            rows.push(Row::Note("deleted".to_owned()));
        }
    }
    rows
}

/// The path of the file that `row` is in.
pub(crate) fn path_at(rows: &[Row], row: usize) -> Option<&str> {
    rows.get(..=row)?.iter().rev().find_map(|row| match row {
        Row::File { path, .. } => Some(path.as_str()),
        _ => None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_files_line_numbers_and_lines_that_look_like_headers() {
        let rows = parse(
            "diff --git a/a b.sql b/a b.sql\nindex 1..2 100644\n--- a/a b.sql\n+++ b/a b.sql\n\
             @@ -4,3 +4,3 @@ fn x()\n same\n--- old comment\n+++ new\n last\n\
             \\ No newline at end of file\n\
             diff --git a/n b/n\nnew file mode 100644\n--- /dev/null\n+++ b/n\n@@ -0,0 +1 @@\n+one",
        );
        let text = str::to_owned;
        assert_eq!(
            rows,
            [
                Row::File {
                    path: text("a b.sql"),
                    added: 1,
                    removed: 1
                },
                Row::Hunk(text("fn x()")),
                Row::Same(4, text("same")),
                Row::Removed(5, text("-- old comment")),
                Row::Added(5, text("++ new")),
                Row::Same(6, text("last")),
                Row::File {
                    path: text("n"),
                    added: 1,
                    removed: 0
                },
                Row::Note(text("new file")),
                Row::Hunk(String::new()),
                Row::Added(1, text("one")),
            ]
        );
        assert_eq!(path_at(&rows, 5), Some("a b.sql"));
        assert_eq!(path_at(&rows, 9), Some("n"));
        assert_eq!(parse(""), []);
    }
}
