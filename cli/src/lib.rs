mod app;
mod availability;
mod backup;
mod catalog;
mod config_tx;
mod credentials;
#[cfg(windows)]
mod gui_bridge;
#[cfg(windows)]
mod gui_pipe;
mod history;
mod mcp_admin;
#[path = "../../contracts/mcp/write.rs"]
mod mcp_contract;
#[cfg(windows)]
mod mcp_credential_window;
#[path = "../../contracts/mcp/policy.rs"]
mod mcp_policy;
mod mcp_write;
mod media_server;
mod media_sources;
mod metadata;
mod metadata_edit;
#[cfg(windows)]
mod native_storage;
mod organize;
mod playlist;
mod protocol;
mod relation;
mod render;
mod scan;
mod scan_history;
mod secrets;
mod server_sync;
mod settings;
mod source;
mod source_edit;
mod store;
mod task;
mod tmdb;
mod webdav;

#[cfg(windows)]
pub use gui_bridge::{
    streampath_cli_begin_config, streampath_cli_claim, streampath_cli_config_revision,
    streampath_cli_end_config, streampath_cli_relation_revision, streampath_cli_revision,
    streampath_cli_start,
};

use std::{
    ffi::OsString,
    io::{self, Write},
    path::PathBuf,
    process::ExitCode,
    time::Duration,
};

use clap::{Args, Command, CommandFactory, Parser, Subcommand};
use serde_json::{Value, json};

use crate::{
    catalog::PageArgs,
    protocol::{Envelope, Error, Output, Response, Result, request_id},
    store::Root,
};

const CLI_VERSION: &str = match option_env!("STREAMPATH_CLI_VERSION") {
    Some(version) => version,
    None => env!("CARGO_PKG_VERSION"),
};

#[derive(Parser)]
#[command(
    name = "stream-path",
    version = CLI_VERSION,
    about = "Manage StreamPath data from the command line."
)]
struct Cli {
    /// Select an absolute StreamPath data directory.
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,
    /// Select human-readable text, a table, or a machine-readable JSON object.
    #[arg(long, value_enum, global = true)]
    output: Option<Output>,
    /// Print one JSON object.
    #[arg(long, global = true)]
    json: bool,
    /// Disable color in terminal diagnostics.
    #[arg(long, global = true)]
    no_color: bool,
    /// Disable interactive prompts.
    #[arg(long, global = true)]
    non_interactive: bool,
    /// Bound the operation in seconds.
    #[arg(long, global = true, default_value_t = 30, value_parser = clap::value_parser!(u64).range(1..=3600))]
    timeout: u64,
    /// Supply a UUID to correlate or retry the request.
    #[arg(long, global = true)]
    request_id: Option<String>,
    #[command(subcommand)]
    command: Domain,
}

#[derive(Subcommand)]
enum Domain {
    #[command(hide = true)]
    Mcp {
        #[command(subcommand)]
        command: mcp_write::Command,
    },
    /// Report data root, compatibility, and recovery state.
    Doctor,
    /// Initialize an empty data directory.
    Init,
    /// Inspect, start, or exit the StreamPath desktop application.
    App {
        #[command(subcommand)]
        command: App,
    },
    /// List implemented commands and options.
    Capabilities,
    /// Generate shell completion for both executable names.
    Completion {
        #[arg(value_enum)]
        shell: CompletionShell,
    },
    /// Inspect the interface of an implemented command.
    Schema {
        domain: Option<String>,
        verb: Option<String>,
    },
    /// Read the supported StreamPath settings.
    Config {
        #[command(subcommand)]
        command: Config,
    },
    /// Read playlists from the catalog.
    Playlist {
        #[command(subcommand)]
        command: Playlist,
    },
    /// Read configured catalog roots.
    Root {
        #[command(subcommand)]
        command: Roots,
    },
    /// Browse works and pending resources.
    Library {
        #[command(subcommand)]
        command: Library,
    },
    /// Read work metadata.
    Metadata {
        #[command(subcommand)]
        command: Metadata,
    },
    /// List the versions and files bound to a work.
    Resource {
        #[command(subcommand)]
        command: Resource,
    },
    /// List cataloged episode and special versions by season.
    Episode {
        #[command(subcommand)]
        command: Episode,
    },
    /// Read and edit manual relationships and series.
    Relation {
        #[command(subcommand)]
        command: Relation,
    },
    /// Read and edit StreamPath work favorites.
    Favorite {
        #[command(subcommand)]
        command: Favorite,
    },
    /// Read and edit StreamPath custom collections.
    Collection {
        #[command(subcommand)]
        command: Collection,
    },
    /// Inspect and apply stored change plans.
    Plan {
        #[command(subcommand)]
        command: Plans,
    },
    /// Inspect commit history and prepare an inverse change.
    History {
        #[command(subcommand)]
        command: History,
    },
    /// Look up a recorded write by request UUID.
    Request {
        #[command(subcommand)]
        command: Requests,
    },
    /// List, configure, and validate media sources.
    Source {
        #[command(subcommand)]
        command: Sources,
    },
    /// Inspect or resolve an interrupted local transaction.
    Recover {
        #[command(subcommand)]
        command: Recovery,
    },
    /// Inspect or set the Windows credential for a WebDAV source.
    Secret {
        #[command(subcommand)]
        command: Secret,
    },
    /// Create or verify a consistent catalog and configuration backup.
    Backup {
        #[command(subcommand)]
        command: Backup,
    },
    /// Inspect, wait for, cancel, or restart a foreground library task.
    Task {
        #[command(subcommand)]
        command: Task,
    },
}

#[derive(Clone, Copy, clap::ValueEnum)]
enum CompletionShell {
    Powershell,
}

#[derive(Subcommand)]
enum App {
    Status,
    Version,
    Start {
        /// Select an installed or portable streampath.exe by absolute path.
        #[arg(long)]
        exe: Option<PathBuf>,
    },
    Stop {
        /// Require the process to match this absolute executable path.
        #[arg(long)]
        exe: Option<PathBuf>,
    },
    Restart {
        /// Select an installed or portable streampath.exe by absolute path.
        #[arg(long)]
        exe: Option<PathBuf>,
    },
}

#[derive(Subcommand)]
enum Config {
    List,
    Get {
        key: String,
    },
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
}

#[derive(Subcommand)]
enum Playlist {
    List {
        #[arg(long)]
        source: Option<String>,
        #[command(flatten)]
        page: PageArgs,
    },
    Get {
        id: String,
        #[arg(long)]
        live: bool,
        #[command(flatten)]
        page: PageArgs,
    },
    /// Export the current order as a reviewable playlist.create plan.
    Export {
        id: String,
        #[arg(long)]
        file: PathBuf,
    },
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
}

#[derive(Subcommand)]
enum Plans {
    Get {
        id: String,
    },
    Apply {
        id: String,
        #[arg(long)]
        confirm: Option<String>,
    },
}

#[derive(Subcommand)]
enum History {
    Status,
    Log {
        #[command(flatten)]
        page: PageArgs,
    },
    Show {
        commit: String,
    },
    Diff {
        from: String,
        to: String,
        #[command(flatten)]
        page: PageArgs,
    },
    Revert {
        commit: String,
        #[arg(long)]
        dry_run: bool,
    },
    Checkpoint {
        #[arg(long)]
        name: String,
    },
}

#[derive(Subcommand)]
enum Requests {
    Get { receipt_id: String },
}

#[derive(Subcommand)]
enum Sources {
    List,
    Get {
        id: String,
    },
    Test {
        id: String,
    },
    /// Show the operations available for this configured source.
    Capabilities {
        id: String,
    },
    /// Read the libraries visible to the connected Jellyfin or Emby account.
    Libraries {
        id: String,
    },
    /// Sync a Jellyfin or Emby account to the local catalog while the desktop is closed.
    Sync {
        id: String,
    },
    /// Read the connected account's state for a catalog resource.
    AccountGet {
        id: String,
        #[arg(long)]
        resource: i64,
    },
    /// Set watched or favorite state for the connected account.
    AccountSet {
        id: String,
        #[arg(long)]
        resource: i64,
        #[arg(long, value_enum)]
        field: media_server::StateField,
        #[arg(long, action = clap::ArgAction::Set, required = true)]
        value: bool,
        #[arg(long)]
        dry_run: bool,
    },
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
    Add {
        #[arg(long = "type", value_enum)]
        kind: source::SourceKind,
        #[arg(long)]
        name: String,
        #[arg(long)]
        path: Option<PathBuf>,
        #[arg(long)]
        url: Option<String>,
        #[arg(long)]
        username: Option<String>,
    },
}

#[derive(Subcommand)]
enum Recovery {
    Status,
    Check,
    Run {
        #[arg(long)]
        dry_run: bool,
    },
}

#[derive(Subcommand)]
enum Secret {
    Status {
        #[arg(long, required_unless_present = "tmdb", conflicts_with = "tmdb")]
        source: Option<String>,
        #[arg(long)]
        tmdb: bool,
    },
    Set {
        #[arg(long, required_unless_present = "tmdb", conflicts_with = "tmdb")]
        source: Option<String>,
        #[arg(long)]
        tmdb: bool,
        #[arg(long, required_unless_present = "stdin", conflicts_with = "stdin")]
        interactive: bool,
        #[arg(long, required_unless_present = "interactive")]
        stdin: bool,
    },
}

#[derive(Subcommand)]
enum Backup {
    Create {
        #[arg(long)]
        file: PathBuf,
    },
    Verify {
        file: PathBuf,
    },
    Restore {
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
}

#[derive(Subcommand)]
enum Task {
    List {
        #[command(flatten)]
        page: PageArgs,
    },
    Get {
        id: String,
    },
    Wait {
        id: String,
    },
    Cancel {
        id: String,
    },
    Resume {
        id: String,
    },
}

#[derive(Subcommand)]
enum Roots {
    List {
        #[arg(long)]
        source: Option<String>,
        #[command(flatten)]
        page: PageArgs,
    },
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
    Add {
        #[arg(long)]
        source: String,
        #[arg(long)]
        path: String,
        #[arg(long)]
        name: String,
        #[arg(long = "type", value_enum, default_value = "mixed")]
        kind: source::MediaKind,
    },
}

#[derive(Args)]
struct LibraryFilter {
    #[arg(long)]
    source: Option<String>,
    #[arg(long, value_parser = clap::value_parser!(i64).range(1..))]
    root: Option<i64>,
    #[command(flatten)]
    page: PageArgs,
}

#[derive(Args)]
struct WorkFilter {
    #[command(flatten)]
    library: LibraryFilter,
    /// Match a film or TV series before paginating the results.
    #[arg(long, value_parser = ["movie", "tv"])]
    kind: Option<String>,
    #[arg(long, value_parser = clap::value_parser!(i64).range(1..=9999))]
    year: Option<i64>,
    /// Include the source IDs and scan roots contributing present versions.
    #[arg(long)]
    include_sources: bool,
}

#[derive(Args, Default)]
struct EpisodeFilter {
    /// Match a catalog season. Season 0 is used for specials.
    #[arg(long, value_parser = clap::value_parser!(i64).range(0..))]
    season: Option<i64>,
    #[arg(long, requires = "season", value_parser = clap::value_parser!(i64).range(0..))]
    episode: Option<i64>,
}

#[derive(Subcommand)]
enum Library {
    List(WorkFilter),
    Search {
        text: String,
        #[command(flatten)]
        filter: WorkFilter,
    },
    Get {
        identity: String,
    },
    Pending(LibraryFilter),
    Stats,
    /// Report catalog availability across selected sources.
    Audit {
        #[command(flatten)]
        filter: LibraryFilter,
        #[arg(long)]
        all: bool,
        #[arg(long)]
        live: bool,
    },
    /// Write a source-filtered catalog inventory as a JSON file.
    Export {
        #[arg(long)]
        source: Option<String>,
        #[arg(long, value_parser = clap::value_parser!(i64).range(1..))]
        root: Option<i64>,
        #[arg(long)]
        file: PathBuf,
    },
    Scan {
        #[arg(long, value_parser = clap::value_parser!(i64).range(1..))]
        root: i64,
        /// Wait for the scan to complete. Local scans run in the foreground.
        #[arg(long)]
        wait: bool,
    },
    Scrape {
        #[arg(long, value_parser = clap::value_parser!(i64).range(1..))]
        root: i64,
        #[arg(long, default_value_t = 50, value_parser = clap::value_parser!(u32).range(1..=100))]
        limit: u32,
        /// Wait for the foreground scrape to complete.
        #[arg(long)]
        wait: bool,
    },
}

#[derive(Subcommand)]
enum Metadata {
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
    Get {
        identity: String,
    },
    ManualCreate {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
    Search {
        text: String,
        #[arg(long = "type")]
        kind: Option<String>,
    },
}

#[derive(Subcommand)]
enum Resource {
    List {
        identity: String,
        #[command(flatten)]
        filter: LibraryFilter,
        #[command(flatten)]
        episodes: EpisodeFilter,
    },
}

#[derive(Subcommand)]
enum Episode {
    List {
        identity: String,
        #[arg(long)]
        source: Option<String>,
        #[command(flatten)]
        page: PageArgs,
    },
}

#[derive(Subcommand)]
enum Relation {
    List {
        identity: String,
        #[command(flatten)]
        page: PageArgs,
    },
    /// Preview or save a batch of relationship and series edits.
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
    /// List manual series and their member counts.
    SeriesList {
        #[command(flatten)]
        page: PageArgs,
    },
    /// Read a manual series, its members, and its presentation order.
    SeriesGet { id: String },
}

const CONFIG_COLUMNS: &[(&str, &str)] = &[
    ("key", "Key"),
    ("value", "Value"),
    ("type", "Type"),
    ("effect", "Applies"),
];

#[derive(Subcommand)]
enum Favorite {
    List {
        #[command(flatten)]
        page: PageArgs,
    },
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
}

#[derive(Subcommand)]
enum Collection {
    List {
        #[command(flatten)]
        page: PageArgs,
    },
    Get {
        id: String,
    },
    Plan {
        #[arg(long)]
        file: PathBuf,
        #[arg(long)]
        dry_run: bool,
    },
}

pub fn main() -> ExitCode {
    ExitCode::from(run_command())
}

#[cfg(all(windows, feature = "shared-cli"))]
#[unsafe(no_mangle)]
pub extern "C" fn streampath_cli_command_v1() -> u8 {
    run_command()
}

fn run_command() -> u8 {
    let args: Vec<OsString> = std::env::args_os().collect();
    let requested_json = args
        .iter()
        .take_while(|arg| *arg != "--")
        .any(|arg| arg == "--json" || arg == "--output=json")
        || args
            .windows(2)
            .take_while(|pair| pair[0] != "--")
            .any(|pair| pair[0] == "--output" && pair[1] == "json");
    let mut parser = Cli::command().color(clap::ColorChoice::Never);
    let args = match parser.try_get_matches_from_mut(args) {
        Ok(matches) => matches,
        Err(error) => {
            if error.exit_code() == 0 || !requested_json {
                let _ = error.print();
                return error.exit_code() as u8;
            }
            let error = Error::new("INVALID_ARGUMENT", 2, "Invalid command or arguments.")
                .with_hint("Use --help or schema to inspect the available arguments.");
            return fail(request_id(None).unwrap_or_default(), &error, Output::Json);
        }
    };
    let cli = match <Cli as clap::FromArgMatches>::from_arg_matches(&args) {
        Ok(cli) => cli,
        Err(error) => {
            let _ = error.print();
            return error.exit_code() as u8;
        }
    };
    let output = if cli.json {
        Output::Json
    } else {
        cli.output.unwrap_or(Output::Text)
    };
    let id = match request_id(cli.request_id.as_deref()) {
        Ok(id) => id,
        Err(error) => return fail(request_id(None).unwrap_or_default(), &error, output),
    };
    if cli.json && cli.output.is_some_and(|mode| mode != Output::Json) {
        return fail(
            id,
            &Error::invalid("output", "Use --json with JSON output only."),
            output,
        );
    }
    let completion = matches!(cli.command, Domain::Completion { .. });
    match run(cli, &id) {
        Ok(response) => {
            if completion && output == Output::Text {
                let script = response.data["script"]
                    .as_str()
                    .expect("Completion response contains a script");
                return match io::stdout().lock().write_all(script.as_bytes()) {
                    Ok(()) => 0,
                    Err(error) if error.kind() == io::ErrorKind::BrokenPipe => 0,
                    Err(error) => fail(id, &error.into(), output),
                };
            }
            let columns = response.columns;
            let envelope = Envelope::success(id, response);
            print_result(&envelope, output, columns)
        }
        Err(error) => fail(id, &error, output),
    }
}

fn fail(id: String, error: &Error, output: Output) -> u8 {
    if output == Output::Json {
        let _ = print_result(&Envelope::failure(id, error), output, &[]);
    } else {
        eprintln!("{error}");
        if let Some(hint) = &error.hint {
            eprintln!("{hint}");
        }
    }
    error.exit
}

fn print_result(envelope: &Envelope, output: Output, columns: &[(&str, &str)]) -> u8 {
    match render::emit(envelope, output, columns) {
        Ok(()) => 0,
        Err(error) if error.kind() == std::io::ErrorKind::BrokenPipe => 0,
        Err(error) => {
            eprintln!("Could not write the result: {error}");
            1
        }
    }
}

fn run(cli: Cli, id: &str) -> Result<Response> {
    let root = || Root::resolve(cli.data_dir.as_deref());
    let timeout = Duration::from_secs(cli.timeout);
    match cli.command {
        Domain::Mcp { command } => {
            let explicit = cli.data_dir.as_deref().ok_or_else(|| {
                Error::invalid(
                    "dataDir",
                    "MCP invocation requires an explicit data directory.",
                )
            })?;
            mcp_write::run(&Root::resolve(Some(explicit))?, timeout, id, command)
        }
        Domain::Doctor => {
            let status = match root() {
                Ok(root) => root.status()?,
                Err(error) => json!({"path":null,"status":"unavailable","error":error.data()}),
            };
            Ok(Response::item(
                json!({"version":CLI_VERSION,"apiVersion":"1","dataRoot":status}),
            ))
        }
        Domain::App {
            command: App::Status,
        } => app::status(root()?.status()?),
        Domain::App {
            command: App::Version,
        } => Ok(Response::item(json!({
            "version":CLI_VERSION, "apiVersion":"1","architecture":std::env::consts::ARCH,
        }))),
        Domain::App { command } => app::run(command, timeout),
        Domain::Init => {
            let path = cli
                .data_dir
                .as_deref()
                .ok_or_else(|| Error::invalid("dataDir", "Init requires --data-dir."))?;
            Ok(Response {
                status: "committed",
                revision: Some(0),
                gui_sync: "offline",
                ..Response::item(store::initialize(path, id)?)
            })
        }
        Domain::Capabilities => Ok(Response::item(command_schema(None, None)?)),
        Domain::Completion {
            shell: CompletionShell::Powershell,
        } => {
            let mut script = Vec::new();
            clap_complete::aot::generate(
                clap_complete::aot::PowerShell,
                &mut Cli::command(),
                "stream-path",
                &mut script,
            );
            let script = String::from_utf8(script)
                .map_err(|_| Error::integrity("The completion script is not UTF-8."))?
                .replacen(
                    "-CommandName 'stream-path'",
                    "-CommandName 'stream-path','spc'",
                    1,
                );
            Ok(Response::item(
                json!({"shell":"powershell","script":script}),
            ))
        }
        Domain::Schema { domain, verb } => Ok(Response::item(command_schema(
            domain.as_deref(),
            verb.as_deref(),
        )?)),
        Domain::Config { command } => {
            let root = root()?;
            if let Config::Plan { file, dry_run } = command {
                let draft = settings::read_draft(&file)?;
                let local = settings::make(&root, timeout, &draft, dry_run);
                #[cfg(windows)]
                if !dry_run {
                    return gui_bridge::forward(local, &root, id, timeout, || {
                        let draft = String::from_utf8(draft)
                            .map_err(|_| Error::invalid("file", "The plan must be UTF-8."))?;
                        Ok(gui_bridge::Action::ConfigPlan { draft })
                    });
                }
                return local;
            }
            let settings = store::config_values(&root.read_config()?)?;
            match command {
                Config::List => Ok(Response::rows(json!({"items":settings}), CONFIG_COLUMNS)),
                Config::Get { key } => settings
                    .into_iter()
                    .find(|setting| setting["key"] == key)
                    .map(Response::item)
                    .ok_or_else(|| Error::not_found("The setting is not in the CLI registry.")),
                Config::Plan { .. } => unreachable!("Plans are handled before queries"),
            }
        }
        Domain::Playlist { command } => match command {
            Playlist::List { source, page } => {
                catalog::playlists(&root()?, timeout, source.as_deref(), &page)
            }
            Playlist::Get { id, page, live } => {
                catalog::playlist(&root()?, timeout, &id, &page, live)
            }
            Playlist::Export { id, file } => playlist::export(&root()?, timeout, &id, &file),
            Playlist::Plan { file, dry_run } => {
                make_plan(&root()?, timeout, id, &file, dry_run, "playlist")
            }
        },
        Domain::Root {
            command: Roots::List { source, page },
        } => catalog::roots(&root()?, timeout, source.as_deref(), &page),
        Domain::Root {
            command: Roots::Plan { file, dry_run },
        } => make_plan(&root()?, timeout, id, &file, dry_run, "root"),
        Domain::Root {
            command:
                Roots::Add {
                    source,
                    path,
                    name,
                    kind,
                },
        } => {
            let root = root()?;
            let local = source::add_root(&root, timeout, &source, &path, &name, kind, id);
            #[cfg(windows)]
            let local = gui_bridge::forward(local, &root, id, timeout, || {
                Ok(gui_bridge::Action::AddRoot {
                    source,
                    path,
                    name,
                    kind,
                })
            });
            local
        }
        Domain::Library { command } => match command {
            Library::List(filter) => catalog::works(&root()?, timeout, None, &filter),
            Library::Search { text, filter } => {
                catalog::works(&root()?, timeout, Some(&text), &filter)
            }
            Library::Get { identity } => catalog::work(&root()?, timeout, &identity),
            Library::Pending(filter) => catalog::resources(
                &root()?,
                timeout,
                None,
                &filter,
                true,
                &EpisodeFilter::default(),
            ),
            Library::Stats => scan::stats(&root()?, timeout),
            Library::Audit { filter, all, live } => catalog::audit(
                &root()?,
                timeout,
                filter.source.as_deref(),
                filter.root,
                (all, live),
                &filter.page,
            ),
            Library::Export {
                source,
                root: root_id,
                file,
            } => catalog::export(&root()?, timeout, source.as_deref(), root_id, &file),
            Library::Scan {
                root: catalog_root,
                wait,
            } => run_task(
                &root()?,
                timeout,
                id,
                task::Work::Scan { root: catalog_root },
                false,
                wait,
            ),
            Library::Scrape {
                root: catalog_root,
                limit,
                wait,
            } => run_task(
                &root()?,
                timeout,
                id,
                task::Work::Scrape {
                    root: catalog_root,
                    limit,
                },
                false,
                wait,
            ),
        },
        Domain::Metadata {
            command: Metadata::Get { identity },
        } => catalog::work(&root()?, timeout, &identity),
        Domain::Metadata {
            command: Metadata::Plan { file, dry_run },
        } => make_plan(&root()?, timeout, id, &file, dry_run, "metadata"),
        Domain::Metadata {
            command: Metadata::ManualCreate { file, dry_run },
        } => metadata::manual_create(&root()?, timeout, &file, dry_run, id),
        Domain::Metadata {
            command: Metadata::Search { text, kind },
        } => tmdb::search(&root()?, timeout, &text, kind.as_deref()),
        Domain::Resource {
            command:
                Resource::List {
                    identity,
                    filter,
                    episodes,
                },
        } => catalog::resources(
            &root()?,
            timeout,
            Some(&identity),
            &filter,
            false,
            &episodes,
        ),
        Domain::Episode {
            command:
                Episode::List {
                    identity,
                    source,
                    page,
                },
        } => catalog::episodes(&root()?, timeout, &identity, source.as_deref(), &page),
        Domain::Relation {
            command: Relation::List { identity, page },
        } => catalog::relations(&root()?, timeout, &identity, &page),
        Domain::Relation {
            command: Relation::Plan { file, dry_run },
        } => make_plan(&root()?, timeout, id, &file, dry_run, "relation"),
        Domain::Relation {
            command: Relation::SeriesList { page },
        } => relation::list_series(&root()?, timeout, &page),
        Domain::Relation {
            command: Relation::SeriesGet { id },
        } => relation::get_series(&root()?, timeout, &id),
        Domain::Favorite {
            command: Favorite::List { page },
        } => organize::favorites(&root()?, timeout, &page),
        Domain::Favorite {
            command: Favorite::Plan { file, dry_run },
        } => make_plan(&root()?, timeout, id, &file, dry_run, "favorite"),
        Domain::Collection {
            command: Collection::List { page },
        } => organize::collections(&root()?, timeout, &page),
        Domain::Collection {
            command: Collection::Get { id },
        } => organize::collection(&root()?, timeout, &id),
        Domain::Collection {
            command: Collection::Plan { file, dry_run },
        } => make_plan(&root()?, timeout, id, &file, dry_run, "collection"),
        Domain::Plan { command } => {
            let root = root()?;
            match command {
                Plans::Get { id } => match settings::get(&root, timeout, &id)? {
                    Some(result) => Ok(result),
                    None => match backup::get_plan(&root, timeout, &id)? {
                        Some(result) => Ok(result),
                        None => history::plan(&root, timeout, &id),
                    },
                },
                Plans::Apply {
                    id: plan_id,
                    confirm,
                } => {
                    let local = apply_plan(&root, timeout, &plan_id, confirm.as_deref(), id, true);
                    #[cfg(windows)]
                    let local = gui_bridge::forward(local, &root, id, timeout, || {
                        Ok(gui_bridge::Action::Apply {
                            plan: plan_id,
                            confirm,
                        })
                    });
                    local
                }
            }
        }
        Domain::History { command } => match command {
            History::Status => history::status(&root()?, timeout),
            History::Log { page } => history::log(&root()?, timeout, &page),
            History::Show { commit } => history::show(&root()?, timeout, &commit, false),
            History::Diff { from, to, page } => history::diff(&root()?, timeout, &from, &to, &page),
            History::Revert { commit, dry_run } => {
                let root = root()?;
                let local = revert_plan(&root, timeout, &commit, dry_run);
                #[cfg(windows)]
                if !dry_run {
                    return gui_bridge::forward(local, &root, id, timeout, || {
                        Ok(gui_bridge::Action::Revert { commit })
                    });
                }
                local
            }
            History::Checkpoint { name } => {
                let root = root()?;
                let local = backup::checkpoint(&root, timeout, &name);
                #[cfg(windows)]
                let local = gui_bridge::forward(local, &root, id, timeout, || {
                    Ok(gui_bridge::Action::Checkpoint { name })
                });
                local
            }
        },
        Domain::Request {
            command: Requests::Get { receipt_id: id },
        } => {
            let id = request_id(Some(&id))?;
            history::show(&root()?, timeout, &id, true)
        }
        Domain::Source { command } => match command {
            Sources::List => source::list(&root()?),
            Sources::Get { id } => source::get(&root()?, &id),
            Sources::Test { id } => source::check(&root()?, timeout, &id),
            Sources::Capabilities { id } => source::capabilities(&root()?, &id),
            Sources::Libraries { id } => source::libraries(&root()?, timeout, &id),
            Sources::Sync { id: source_id } => server_sync::sync(&root()?, timeout, &source_id, id),
            Sources::AccountGet { id, resource } => {
                source::account_state(&root()?, timeout, &id, resource, None)
            }
            Sources::AccountSet {
                id,
                resource,
                field,
                value,
                dry_run,
            } => source::account_state(
                &root()?,
                timeout,
                &id,
                resource,
                Some((field, value, dry_run)),
            ),
            Sources::Plan { file, dry_run } => {
                make_plan(&root()?, timeout, id, &file, dry_run, "source")
            }
            Sources::Add {
                kind,
                name,
                path,
                url,
                username,
            } => {
                let root = root()?;
                let spec = source::Spec {
                    kind,
                    name,
                    path,
                    url,
                    username,
                };
                let local = source::add(&root, timeout, spec.clone(), id);
                #[cfg(windows)]
                let local = gui_bridge::forward(local, &root, id, timeout, || {
                    Ok(gui_bridge::Action::AddSource { spec })
                });
                local
            }
        },
        Domain::Recover { command } => {
            let selected = root()?;
            let run = matches!(command, Recovery::Run { dry_run: false });
            if selected.control().join("credential-recovery.json").exists() {
                secrets::recover(&selected, timeout, run)
            } else {
                config_tx::recovery(&selected, timeout, run)
            }
        }
        Domain::Secret { command } => match command {
            Secret::Status { source, tmdb } => {
                secrets::status(&root()?, secret_scope(source.as_deref(), tmdb)?)
            }
            Secret::Set {
                source,
                tmdb,
                interactive,
                stdin: _,
            } => {
                if interactive && cli.non_interactive {
                    return Err(Error::invalid(
                        "interactive",
                        "Interactive input is disabled.",
                    ));
                }
                secrets::set(
                    &root()?,
                    timeout,
                    secret_scope(source.as_deref(), tmdb)?,
                    id,
                    interactive,
                )
            }
        },
        Domain::Backup { command } => match command {
            Backup::Create { file } => {
                let root = root()?;
                let file = std::path::absolute(file)?;
                let local = backup::create(&root, timeout, &file);
                #[cfg(windows)]
                let local = gui_bridge::forward(local, &root, id, timeout, || {
                    Ok(gui_bridge::Action::Backup { file })
                });
                local
            }
            Backup::Verify { file } => backup::verify(&file),
            Backup::Restore { file, dry_run } => {
                backup::plan_restore(&root()?, timeout, &file, dry_run)
            }
        },
        Domain::Task { command } => {
            let root = root()?;
            match command {
                Task::List { page } => task::list(&root, timeout, &page),
                Task::Get { id } => task::get(&root, timeout, &id),
                Task::Wait { id } => task::wait(&root, timeout, &id),
                Task::Cancel { id } => task::cancel(&root, timeout, &id),
                Task::Resume { id } => {
                    let id = request_id(Some(&id))?;
                    let work = task::get(&root, timeout, &id)?;
                    if work.data["state"] == "completed" {
                        return Ok(work);
                    }
                    let catalog_root = work.data["rootId"]
                        .as_i64()
                        .ok_or_else(|| Error::integrity("The task has no catalog root."))?;
                    let work = match work.data["kind"].as_str() {
                        Some("library.scan") => task::Work::Scan { root: catalog_root },
                        Some("library.scrape") => {
                            let limit = work.data["limit"]
                                .as_u64()
                                .and_then(|value| u32::try_from(value).ok())
                                .ok_or_else(|| {
                                    Error::integrity("The scrape task has no candidate limit.")
                                })?;
                            task::Work::Scrape {
                                root: catalog_root,
                                limit,
                            }
                        }
                        _ => {
                            return Err(Error::new(
                                "UNSUPPORTED",
                                2,
                                "This task does not support resume.",
                            ));
                        }
                    };
                    run_task(&root, timeout, &id, work, true, false)
                }
            }
        }
    }
}

fn make_plan(
    root: &Root,
    timeout: Duration,
    id: &str,
    file: &std::path::Path,
    dry_run: bool,
    domain: &str,
) -> Result<Response> {
    let draft = history::read_draft(file)?;
    let local = history::make(root, timeout, &draft, dry_run, domain);
    #[cfg(windows)]
    if !dry_run {
        return gui_bridge::forward(local, root, id, timeout, || {
            let draft = String::from_utf8(draft)
                .map_err(|_| Error::invalid("file", "The plan must be UTF-8."))?;
            Ok(match domain {
                "source" => gui_bridge::Action::SourcePlan { draft },
                "root" => gui_bridge::Action::RootPlan { draft },
                "playlist" => gui_bridge::Action::Plan { draft },
                "metadata" => gui_bridge::Action::MetadataPlan { draft },
                "relation" => gui_bridge::Action::RelationPlan { draft },
                "favorite" => gui_bridge::Action::FavoritePlan { draft },
                "collection" => gui_bridge::Action::CollectionPlan { draft },
                _ => unreachable!("Only supported command domains create plans"),
            })
        });
    }
    local
}

fn run_task(
    root: &Root,
    timeout: Duration,
    id: &str,
    work: task::Work,
    resume: bool,
    wait: bool,
) -> Result<Response> {
    let local = work.run(root, timeout, id, resume, || {});
    #[cfg(windows)]
    let local = gui_bridge::forward(local, root, id, timeout, || {
        Ok(gui_bridge::Action::RunTask { work, resume })
    });
    let response = local?;
    if wait && response.status == "accepted" {
        return task::wait(root, timeout, id);
    }
    Ok(response)
}

fn apply_plan(
    root: &Root,
    timeout: Duration,
    plan: &str,
    confirm: Option<&str>,
    request: &str,
    offline: bool,
) -> Result<Response> {
    if let Some(result) = settings::apply(root, timeout, plan, request)? {
        return Ok(result);
    }
    if offline && let Some(result) = backup::apply_plan(root, timeout, plan, confirm, request)? {
        return Ok(result);
    }
    if !offline && backup::get_plan(root, timeout, plan)?.is_some() {
        return Err(Error::busy("Close the GUI before applying a restore plan."));
    }
    history::apply(root, timeout, plan, confirm, request, offline)
}

fn revert_plan(root: &Root, timeout: Duration, commit: &str, dry_run: bool) -> Result<Response> {
    if let Some(plan) = settings::revert(root, timeout, commit, dry_run)? {
        return Ok(plan);
    }
    history::revert(root, timeout, commit, dry_run)
}

fn secret_scope(source: Option<&str>, tmdb: bool) -> Result<&str> {
    if tmdb {
        return Ok(secrets::TMDB_SCOPE);
    }
    let source = source
        .filter(|source| *source != secrets::TMDB_SCOPE)
        .ok_or_else(|| Error::invalid("source", "Select a WebDAV source or --tmdb."))?;
    Ok(source)
}

fn command_schema(domain: Option<&str>, verb: Option<&str>) -> Result<Value> {
    let mut root = Cli::command();
    root.build();
    let selected = match domain {
        Some(domain) => root
            .find_subcommand(domain)
            .filter(|child| !child.is_hide_set())
            .ok_or_else(|| Error::not_found("The command domain is not implemented."))?,
        None => &root,
    };
    let selected = match verb {
        Some(verb) => selected
            .find_subcommand(verb)
            .ok_or_else(|| Error::not_found("The command is not implemented."))?,
        None => selected,
    };
    Ok(json!({
        "command":describe_command(selected),
        "apiVersion":"1",
        "envelopeSchema": serde_json::from_str::<Value>(include_str!("../../contracts/cli/contract.schema.json"))
            .map_err(|_| Error::integrity("The bundled API schema is invalid."))?,
    }))
}

fn describe_command(command: &Command) -> Value {
    let args: Vec<_> = command.get_arguments().map(|arg| json!({
        "name":arg.get_id().as_str(),"long":arg.get_long(),"required":arg.is_required_set(),
        "values":arg.get_possible_values().iter().map(|value| value.get_name()).collect::<Vec<_>>(),
        "default":arg.get_default_values().iter().map(|value| value.to_string_lossy()).collect::<Vec<_>>(),
        "description":arg.get_help().map(ToString::to_string),
    })).collect();
    json!({
        "name":command.get_name(),"description":command.get_about().map(ToString::to_string),"arguments":args,
        "commands":command.get_subcommands().filter(|child| child.get_name()!="help" && !child.is_hide_set()).map(describe_command).collect::<Vec<_>>(),
    })
}
