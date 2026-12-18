#[cfg(all(windows, feature = "shared-cli"))]
mod windows_launch;

#[cfg(all(windows, feature = "shared-cli"))]
fn main() -> std::process::ExitCode {
    windows_launch::main()
}

#[cfg(not(all(windows, feature = "shared-cli")))]
fn main() -> std::process::ExitCode {
    streampath_cli::main()
}
