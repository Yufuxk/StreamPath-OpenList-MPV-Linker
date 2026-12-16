use std::io::{self, Write};

use serde_json::Value;
use unicode_width::UnicodeWidthStr;

use crate::protocol::{Envelope, Output};

pub fn emit(envelope: &Envelope, output: Output, columns: &[(&str, &str)]) -> io::Result<()> {
    let stdout = io::stdout();
    let mut stream = stdout.lock();
    if output == Output::Json {
        serde_json::to_writer(&mut stream, envelope)?;
        return stream.write_all(b"\n");
    }
    if let Some(items) = envelope.data.get("items").and_then(Value::as_array)
        && !columns.is_empty()
    {
        render_rows(&mut stream, columns, items)?;
        if items.is_empty() {
            writeln!(stream, "0 results")?;
        }
        if let Some(cursor) = envelope
            .data
            .pointer("/page/nextCursor")
            .and_then(Value::as_str)
        {
            writeln!(stream, "Next page: --cursor {cursor}")?;
        }
        return Ok(());
    }
    if let Some(fields) = envelope.data.as_object() {
        let rows: Vec<(&str, String)> = fields
            .iter()
            .map(|(key, value)| (key.as_str(), display(value)))
            .collect();
        if output == Output::Table {
            let width = rows
                .iter()
                .map(|(key, _)| key.len())
                .max()
                .unwrap_or(5)
                .max(5);
            writeln!(stream, "{:<width$}  Value", "Field")?;
            for (key, value) in rows {
                writeln!(stream, "{key:<width$}  {value}")?;
            }
        } else {
            for (key, value) in rows {
                writeln!(stream, "{key}: {value}")?;
            }
        }
    }
    Ok(())
}

fn render_rows(
    stream: &mut impl Write,
    columns: &[(&str, &str)],
    items: &[Value],
) -> io::Result<()> {
    let rows: Vec<Vec<String>> = items
        .iter()
        .map(|item| {
            columns
                .iter()
                .map(|(key, _)| display(&item[*key]))
                .collect()
        })
        .collect();
    let widths: Vec<usize> = columns
        .iter()
        .enumerate()
        .map(|(index, (_, title))| {
            rows.iter()
                .map(|row| row[index].as_str().width())
                .fold(title.width(), usize::max)
        })
        .collect();
    let headings: Vec<String> = columns
        .iter()
        .map(|(_, title)| (*title).to_owned())
        .collect();
    write_row(stream, &headings, &widths, None)?;
    for (row, item) in rows.iter().zip(items) {
        write_row(stream, row, &widths, Some((item, columns)))?;
    }
    Ok(())
}

type ColumnValues<'a> = (&'a Value, &'a [(&'a str, &'a str)]);

fn write_row(
    stream: &mut impl Write,
    row: &[String],
    widths: &[usize],
    values: Option<ColumnValues<'_>>,
) -> io::Result<()> {
    for (index, cell) in row.iter().enumerate() {
        let padding = widths[index] - cell.as_str().width();
        let numeric = values.is_some_and(|(item, columns)| item[columns[index].0].is_number());
        if index > 0 {
            stream.write_all(b"  ")?;
        }
        if numeric {
            write!(stream, "{:padding$}", "")?;
        }
        write!(stream, "{cell}")?;
        if !numeric && index + 1 < row.len() {
            write!(stream, "{:padding$}", "")?;
        }
    }
    writeln!(stream)
}

fn display(value: &Value) -> String {
    match value {
        Value::Null => "-".to_owned(),
        Value::String(value) => value
            .chars()
            .map(|c| if c.is_control() { ' ' } else { c })
            .collect(),
        _ => value.to_string(),
    }
}
