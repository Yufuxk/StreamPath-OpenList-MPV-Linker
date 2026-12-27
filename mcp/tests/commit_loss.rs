use std::{
    env,
    io::{self, Write},
    process::{Command, ExitCode, Stdio},
    thread,
    time::Duration,
};

fn main() -> ExitCode {
    let args = env::args_os().skip(1).collect::<Vec<_>>();
    let mode = env::var("SP_MCP_TEST_FAULT").unwrap_or_default();
    let execute = args
        .windows(2)
        .any(|pair| pair[0] == "mcp" && pair[1] == "execute");
    if mode == "synthetic-tmdb"
        && args
            .windows(2)
            .any(|pair| pair[0] == "metadata" && pair[1] == "search")
    {
        assert!(args.ends_with(&[
            "metadata".into(),
            "search".into(),
            "--type".into(),
            "movie".into(),
            "--".into(),
            "--fixture-title".into()
        ]));
        const CANDIDATES: &str = r#"{"apiVersion":"1","ok":true,"status":"ok","data":{"items":[{"identity":"tmdb:movie:9001","title":"Synthetic TMDB candidate","kind":"movie","year":2024,"source":"tmdb"}],"servicePage":1,"totalPages":1},"warnings":[]}"#;
        println!("{CANDIDATES}");
        return ExitCode::SUCCESS;
    }
    if execute && mode == "timed-out" {
        thread::sleep(Duration::from_secs(20));
        return ExitCode::FAILURE;
    }
    let real = env::current_exe()
        .unwrap()
        .with_file_name("real")
        .join("spc.exe");
    let result = Command::new(real)
        .args(&args)
        .stdin(Stdio::inherit())
        .output()
        .unwrap();
    if result.status.success() && execute && mode == "committed-unknown" {
        const UNKNOWN: &str = r#"{"apiVersion":"1","ok":false,"status":"rejected","error":{"code":"COMMIT_UNKNOWN"},"data":null,"warnings":[]}"#;
        println!("{UNKNOWN}");
        return ExitCode::from(5);
    }
    io::stdout().write_all(&result.stdout).unwrap();
    io::stderr().write_all(&result.stderr).unwrap();
    ExitCode::from(result.status.code().unwrap_or(1) as u8)
}
