use std::{
    fmt::Display,
    path::{Path, PathBuf},
};

use rmcp::{
    model::CallToolResult,
    schemars::{self, JsonSchema},
};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::{RootStatus, StreamPath};
use streampath_mcp::cli::{self, Failure, Result};

#[derive(Default, Deserialize, JsonSchema)]
#[serde(deny_unknown_fields)]
struct PageInput {
    /// Maximum 50 rows for local reads and 10 for live probes. Defaults to 20 or 5 respectively.
    limit: Option<u16>,
    /// The opaque nextCursor from the previous page of this same query, with unchanged filters and dataDir.
    cursor: Option<String>,
}

#[derive(Default, Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Scope {
    /// Stable source ID from inspect_source or a catalog location.
    source_id: Option<String>,
    /// Numeric scan root ID from inspect_root or a catalog location.
    root_id: Option<i64>,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
enum WorkKind {
    Movie,
    Tv,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SearchInput {
    /// Absolute StreamPath data directory selected by the user. Discover candidates with get_context.
    data_dir: PathBuf,
    /// Partial title or original title. Omit to list cataloged works.
    title: Option<String>,
    kind: Option<WorkKind>,
    /// Release year for a movie or first air year for a series.
    year: Option<i64>,
    #[serde(default)]
    scope: Scope,
    #[serde(default)]
    page: PageInput,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct WorkInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    /// Stable workIdentity returned by search_library. Titles and numeric resource IDs identify different things.
    work_identity: String,
    #[serde(default)]
    include_overview: bool,
}

#[derive(Default, Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum VersionQuery {
    #[default]
    Resources,
    /// A page of resource versions for the specified season or episode.
    Season { season: u32, episode: Option<u32> },
    /// A page of season and episode summaries. This view accepts sourceId only.
    Episodes,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct VersionsInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    /// Stable workIdentity returned by search_library or a playlist entry.
    work_identity: String,
    #[serde(default)]
    query: VersionQuery,
    #[serde(default)]
    scope: Scope,
    #[serde(default)]
    page: PageInput,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum AuditQuery {
    Stats,
    Pending {
        #[serde(default)]
        scope: Scope,
        #[serde(default)]
        page: PageInput,
    },
    Catalog {
        #[serde(default)]
        include_present: bool,
        #[serde(default)]
        scope: Scope,
        #[serde(default)]
        page: PageInput,
    },
    Live {
        #[serde(default)]
        scope: Scope,
        #[serde(default)]
        page: PageInput,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct AuditInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    query: AuditQuery,
}

#[derive(Default, Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum SourceQuery {
    #[default]
    List,
    Details {
        source_id: String,
    },
    Capabilities {
        source_id: String,
    },
    ConnectionTest {
        source_id: String,
    },
    ServerLibraries {
        source_id: String,
    },
    CredentialStatus {
        source_id: String,
    },
    AccountState {
        source_id: String,
        resource_id: i64,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct SourceInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    #[serde(default)]
    query: SourceQuery,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct RootInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    /// Stable source ID from inspect_source.
    source_id: Option<String>,
    #[serde(default)]
    page: PageInput,
}

#[derive(Default, Deserialize, JsonSchema)]
#[serde(tag = "view", rename_all = "snake_case", deny_unknown_fields)]
enum ConfigQuery {
    #[default]
    List,
    Setting {
        key: String,
    },
    TmdbCredentialStatus,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct ConfigInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    #[serde(default)]
    query: ConfigQuery,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum PlaylistQuery {
    List {
        source_id: Option<String>,
    },
    Entries {
        /// Stable playlist ID returned by the list view.
        playlist_id: String,
        /// Check listed files/versions on the configured sources for this page.
        #[serde(default)]
        live: bool,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct PlaylistInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    query: PlaylistQuery,
    #[serde(default)]
    page: PageInput,
}

#[derive(Deserialize, JsonSchema)]
#[serde(
    tag = "view",
    rename_all = "snake_case",
    rename_all_fields = "camelCase",
    deny_unknown_fields
)]
enum OrganizationQuery {
    Relations {
        work_identity: String,
        #[serde(default)]
        page: PageInput,
    },
    Series {
        #[serde(default)]
        page: PageInput,
    },
    SeriesDetail {
        series_id: String,
    },
    Favorites {
        #[serde(default)]
        page: PageInput,
    },
    Collections {
        #[serde(default)]
        page: PageInput,
    },
    CollectionDetail {
        collection_id: String,
    },
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct OrganizationInput {
    /// Absolute StreamPath data directory selected by the user.
    data_dir: PathBuf,
    query: OrganizationQuery,
}

struct Query<'a> {
    command: [&'static str; 2],
    options: Vec<String>,
    operand: Option<&'a str>,
    network_scope: Option<&'static str>,
    summary: &'static str,
}

impl<'a> Query<'a> {
    fn new(domain: &'static str, verb: &'static str, summary: &'static str) -> Self {
        Self {
            command: [domain, verb],
            options: Vec::new(),
            operand: None,
            network_scope: None,
            summary,
        }
    }

    fn option(&mut self, name: &'static str, value: impl Display) {
        self.options.push(format!("--{name}={value}"));
    }

    fn flag(&mut self, name: &'static str) {
        self.options.push(format!("--{name}"));
    }

    fn operand(mut self, value: &'a str) -> Self {
        self.operand = Some(value);
        self
    }

    fn live(&mut self, scope: &'static str) {
        self.network_scope = Some(scope);
    }

    fn source(&mut self, source: Option<&str>) {
        if let Some(source) = source {
            self.option("source", source);
        }
    }

    fn scope(&mut self, scope: &Scope) -> Result<()> {
        self.source(scope.source_id.as_deref());
        if let Some(root) = scope.root_id {
            if root <= 0 {
                return Err(Failure::invalid(
                    "rootId must be a positive scan root ID from inspect_root.",
                ));
            }
            self.option("root", root);
        }
        Ok(())
    }

    fn page(&mut self, page: &PageInput) -> Result<()> {
        let (default, max) = if self.network_scope.is_some() {
            (5, 10)
        } else {
            (20, 50)
        };
        let limit = page.limit.unwrap_or(default);
        if !(1..=max).contains(&limit) {
            return Err(Failure::invalid(&format!(
                "page.limit must be between 1 and {max}."
            )));
        }
        self.option("limit", limit);
        if let Some(cursor) = &page.cursor {
            self.option("cursor", cursor);
        }
        Ok(())
    }

    fn args(&self) -> Vec<&str> {
        let mut args = Vec::from(self.command);
        args.extend(self.options.iter().map(String::as_str));
        if let Some(operand) = self.operand {
            args.extend(["--", operand]);
        }
        args
    }
}

pub(crate) fn tool_result(result: Result<Value>) -> CallToolResult {
    match result {
        Ok(data) => CallToolResult::structured(data),
        Err(error) => error.tool_result(),
    }
}

impl StreamPath {
    async fn media_query(&self, root: &Path, query: Query<'_>) -> Result<Value> {
        if !root.is_absolute() {
            return Err(Failure::invalid(
                "dataDir must be an absolute StreamPath data directory confirmed by the user.",
            ));
        }
        let _query = self.query_gate.lock().await;
        let mut warnings = cli::version(&self.spc).await?.warnings;
        let doctor = cli::query(&self.spc, &["doctor"], Some(root)).await?;
        let root_data = &doctor.data["dataRoot"];
        if root_data["status"] == "unavailable" {
            let code = root_data["error"]["code"]
                .as_str()
                .ok_or_else(Failure::response)?;
            return Err(Failure::rejected(code));
        }
        let health: RootStatus =
            serde_json::from_value(root_data.clone()).map_err(|_| Failure::response())?;
        if health.pending_recovery {
            return Err(Failure::rejected("RECOVERY_REQUIRED"));
        }
        if health.config_status != "ok" {
            return Err(Failure::rejected(&health.config_status));
        }
        if health.catalog_status != "ok" {
            return Err(Failure::rejected(&health.catalog_status));
        }
        if !matches!(health.catalog_version, Some(19 | 20)) {
            return Err(Failure::rejected("INCOMPATIBLE_SCHEMA"));
        }
        warnings.extend(doctor.warnings);
        let reply = cli::query(&self.spc, &query.args(), Some(root)).await?;
        warnings.extend(reply.warnings);
        Ok(json!({
            "summary":query.summary,"dataRoot":health.path,"revision":reply.revision,
            "networkScope":query.network_scope,"data":reply.data,"warnings":warnings,
        }))
    }

    pub(crate) async fn search(&self, input: SearchInput) -> Result<Value> {
        let mut query = if let Some(title) = &input.title {
            if title.trim().is_empty() {
                return Err(Failure::invalid(
                    "Provide a non-empty title or omit it to browse the catalog.",
                ));
            }
            Query::new(
                "library",
                "search",
                "Compare workIdentity, year, kind and locations before choosing a result.",
            )
            .operand(title)
        } else {
            Query::new(
                "library",
                "list",
                "Cataloged works and their known source locations.",
            )
        };
        query.scope(&input.scope)?;
        if let Some(kind) = input.kind {
            query.option(
                "kind",
                match kind {
                    WorkKind::Movie => "movie",
                    WorkKind::Tv => "tv",
                },
            );
        }
        if let Some(year) = input.year {
            query.option("year", year);
        }
        query.flag("include-sources");
        query.page(&input.page)?;
        let mut result = self.media_query(&input.data_dir, query).await?;
        for item in items(&mut result)? {
            rename(item, "identity", "workIdentity")?;
            item["catalogAvailability"] = json!("present");
            item.as_object_mut()
                .ok_or_else(Failure::response)?
                .remove("id");
        }
        result["observation"] = json!("catalog");
        Ok(result)
    }

    pub(crate) async fn work(&self, input: WorkInput) -> Result<Value> {
        let domain = if input.include_overview {
            "metadata"
        } else {
            "library"
        };
        let query = Query::new(
            domain,
            "get",
            "Stored details for the selected workIdentity.",
        )
        .operand(&input.work_identity);
        let mut result = self.media_query(&input.data_dir, query).await?;
        let data = &mut result["data"];
        rename(data, "identity", "workIdentity")?;
        let overview = data
            .as_object_mut()
            .ok_or_else(Failure::response)?
            .remove("overview");
        if input.include_overview
            && let Some(Value::String(mut overview)) = overview
        {
            let truncation = overview.char_indices().nth(1000).map(|(index, _)| index);
            if let Some(index) = truncation {
                overview.truncate(index);
                data["overviewTruncated"] = json!(true);
            }
            data["overview"] = json!(overview);
        }
        Ok(result)
    }

    pub(crate) async fn versions(&self, input: VersionsInput) -> Result<Value> {
        let episodes = matches!(input.query, VersionQuery::Episodes);
        if episodes && input.scope.root_id.is_some() {
            return Err(Failure::invalid(
                "Use the resources view when filtering by rootId.",
            ));
        }
        let (domain, summary) = if episodes {
            (
                "episode",
                "Episode counts from the catalog. Season 0 denotes specials.",
            )
        } else {
            (
                "resource",
                "Cataloged versions. Compare the resource and source IDs; quality and current availability are not inferred.",
            )
        };
        let mut query = Query::new(domain, "list", summary).operand(&input.work_identity);
        query.scope(&input.scope)?;
        if let VersionQuery::Season { season, episode } = input.query {
            query.option("season", season);
            if let Some(episode) = episode {
                query.option("episode", episode);
            }
        }
        query.page(&input.page)?;
        let mut result = self.media_query(&input.data_dir, query).await?;
        if !episodes {
            normalize_resources(&mut result)?;
        }
        result["observation"] = json!("catalog");
        result["workIdentity"] = json!(input.work_identity);
        Ok(result)
    }

    pub(crate) async fn audit(&self, input: AuditInput) -> Result<Value> {
        let (query, observation, pending) = match input.query {
            AuditQuery::Stats => (
                Query::new("library", "stats", "Catalog totals."),
                "catalog",
                false,
            ),
            AuditQuery::Pending { scope, page } => {
                let mut query = Query::new(
                    "library",
                    "pending",
                    "Resources pending catalog organization.",
                );
                query.scope(&scope)?;
                query.page(&page)?;
                (query, "catalog", true)
            }
            AuditQuery::Catalog {
                include_present,
                scope,
                page,
            } => {
                let mut query = Query::new(
                    "library",
                    "audit",
                    "Recorded catalog availability. No live probe was requested.",
                );
                if include_present {
                    query.flag("all");
                }
                query.scope(&scope)?;
                query.page(&page)?;
                (query, "catalog", false)
            }
            AuditQuery::Live { scope, page } => {
                let mut query = Query::new(
                    "library",
                    "audit",
                    "Live observations for this page, alongside catalog records. Unknown observations are inconclusive.",
                );
                query.flag("live");
                query.live("configured_sources_of_resources_on_this_page");
                query.scope(&scope)?;
                query.page(&page)?;
                (query, "live", false)
            }
        };
        let mut result = self.media_query(&input.data_dir, query).await?;
        if pending {
            normalize_resources(&mut result)?;
        }
        result["observation"] = json!(observation);
        Ok(result)
    }

    pub(crate) async fn source(&self, input: SourceInput) -> Result<Value> {
        let (query, list, details) = match &input.query {
            SourceQuery::List => (
                Query::new(
                    "source",
                    "list",
                    "Configured sources. Use sourceId to select a source or list its scan roots.",
                ),
                true,
                false,
            ),
            SourceQuery::Details { source_id } => (
                Query::new(
                    "source",
                    "get",
                    "Non-secret connection details for the selected source.",
                )
                .operand(source_id),
                false,
                true,
            ),
            SourceQuery::Capabilities { source_id } => (
                Query::new(
                    "source",
                    "capabilities",
                    "CLI capabilities of the selected source. MCP tools are listed by get_context.",
                )
                .operand(source_id),
                false,
                false,
            ),
            SourceQuery::ConnectionTest { source_id } => {
                let mut query = Query::new(
                    "source",
                    "test",
                    "Accessible directory or account view reported by the selected source.",
                )
                .operand(source_id);
                query.live("selected_configured_source");
                (query, false, false)
            }
            SourceQuery::ServerLibraries { source_id } => {
                let mut query = Query::new(
                    "source",
                    "libraries",
                    "Library views returned by the configured Jellyfin or Emby account.",
                )
                .operand(source_id);
                query.live("selected_configured_media_server_account");
                (query, false, false)
            }
            SourceQuery::CredentialStatus { source_id } => {
                let mut query = Query::new(
                    "secret",
                    "status",
                    "Credential existence for the selected WebDAV source.",
                );
                query.option("source", source_id);
                (query, false, false)
            }
            SourceQuery::AccountState {
                source_id,
                resource_id,
            } => {
                let mut query = Query::new(
                    "source",
                    "account-get",
                    "Playback and favorite state for this resource on the synced Jellyfin or Emby account.",
                );
                query.option("resource", resource_id);
                query = query.operand(source_id);
                query.live("selected_configured_media_server_account");
                (query, false, false)
            }
        };
        let mut result = self.media_query(&input.data_dir, query).await?;
        if list {
            for source in items(&mut result)? {
                normalize_source(source)?;
            }
        }
        if details {
            normalize_source(&mut result["data"])?;
        }
        Ok(result)
    }

    pub(crate) async fn roots(&self, input: RootInput) -> Result<Value> {
        let mut query = Query::new(
            "root",
            "list",
            "Scan roots and their configured source IDs.",
        );
        query.source(input.source_id.as_deref());
        query.page(&input.page)?;
        let mut result = self.media_query(&input.data_dir, query).await?;
        for root in items(&mut result)? {
            rename(root, "id", "rootId")?;
        }
        Ok(result)
    }

    pub(crate) async fn config(&self, input: ConfigInput) -> Result<Value> {
        let query = match &input.query {
            ConfigQuery::List => Query::new(
                "config",
                "list",
                "Local settings available through the CLI registry.",
            ),
            ConfigQuery::Setting { key } => {
                Query::new("config", "get", "The selected CLI-managed setting.").operand(key)
            }
            ConfigQuery::TmdbCredentialStatus => {
                let mut query = Query::new(
                    "secret",
                    "status",
                    "TMDB credential existence from the local credential store.",
                );
                query.flag("tmdb");
                query
            }
        };
        self.media_query(&input.data_dir, query).await
    }

    pub(crate) async fn playlists(&self, input: PlaylistInput) -> Result<Value> {
        let (mut query, observation) = match &input.query {
            PlaylistQuery::List { source_id } => {
                let mut query = Query::new("playlist", "list", "Cataloged playlist headers.");
                query.source(source_id.as_deref());
                (query, "catalog")
            }
            PlaylistQuery::Entries { playlist_id, live } => {
                let mut query = Query::new(
                    "playlist",
                    "get",
                    "Playlist entries in saved order, with fixed references where recorded.",
                )
                .operand(playlist_id);
                if *live {
                    query.flag("live");
                    query.live("configured_sources_of_playlist_entries_on_this_page");
                }
                (query, if *live { "live" } else { "not_probed" })
            }
        };
        query.page(&input.page)?;
        let mut result = self.media_query(&input.data_dir, query).await?;
        if matches!(input.query, PlaylistQuery::List { .. }) {
            for playlist in items(&mut result)? {
                rename(playlist, "id", "playlistId")?;
            }
        } else {
            rename(&mut result["data"]["playlist"], "id", "playlistId")?;
            let source = result["data"]["playlist"]["sourceId"].clone();
            let cross_source = result["data"]["playlist"]["crossSource"] == true;
            for item in items(&mut result)? {
                if item["sourceId"].is_null() && !cross_source {
                    item["sourceId"] = source.clone();
                }
                item["special"] = json!(item["season"] == 0);
                item["selection"] = json!(if !item["pinnedResourceId"].is_null() {
                    "fixed_resource"
                } else if !item["pinnedPath"].is_null() {
                    "fixed_path"
                } else if item["workIdentity"].is_null() {
                    "recorded_target"
                } else {
                    "work_or_episode"
                });
            }
        }
        result["observation"] = json!(observation);
        Ok(result)
    }

    pub(crate) async fn organization(&self, input: OrganizationInput) -> Result<Value> {
        let (mut query, page) = match &input.query {
            OrganizationQuery::Relations {
                work_identity,
                page,
            } => (
                Query::new(
                    "relation",
                    "list",
                    "Relationships relative to the selected work.",
                )
                .operand(work_identity),
                Some(page),
            ),
            OrganizationQuery::Series { page } => (
                Query::new(
                    "relation",
                    "series-list",
                    "Manual series in the selected catalog.",
                ),
                Some(page),
            ),
            OrganizationQuery::SeriesDetail { series_id } => (
                Query::new(
                    "relation",
                    "series-get",
                    "Manual series members and recorded order.",
                )
                .operand(series_id),
                None,
            ),
            OrganizationQuery::Favorites { page } => (
                Query::new(
                    "favorite",
                    "list",
                    "Favorite works in the selected catalog.",
                ),
                Some(page),
            ),
            OrganizationQuery::Collections { page } => (
                Query::new(
                    "collection",
                    "list",
                    "Custom collections in the selected catalog.",
                ),
                Some(page),
            ),
            OrganizationQuery::CollectionDetail { collection_id } => (
                Query::new(
                    "collection",
                    "get",
                    "Members of the selected custom collection.",
                )
                .operand(collection_id),
                None,
            ),
        };
        if let Some(page) = page {
            query.page(page)?;
        }
        let mut result = self.media_query(&input.data_dir, query).await?;
        match input.query {
            OrganizationQuery::Series { .. } => {
                for item in items(&mut result)? {
                    rename(item, "id", "seriesId")?;
                }
            }
            OrganizationQuery::SeriesDetail { .. } => {
                rename(&mut result["data"], "id", "seriesId")?
            }
            OrganizationQuery::Favorites { .. } => {
                for item in items(&mut result)? {
                    rename(item, "identity", "workIdentity")?;
                }
            }
            OrganizationQuery::Collections { .. } => {
                for item in items(&mut result)? {
                    rename(item, "id", "collectionId")?;
                }
            }
            OrganizationQuery::CollectionDetail { .. } => {
                rename(&mut result["data"], "id", "collectionId")?
            }
            OrganizationQuery::Relations { .. } => {}
        }
        Ok(result)
    }
}

fn items(result: &mut Value) -> Result<&mut Vec<Value>> {
    result["data"]["items"]
        .as_array_mut()
        .ok_or_else(Failure::response)
}

fn rename(item: &mut Value, from: &str, to: &str) -> Result<()> {
    let fields = item.as_object_mut().ok_or_else(Failure::response)?;
    let value = fields.remove(from).ok_or_else(Failure::response)?;
    fields.insert(to.to_owned(), value);
    Ok(())
}

fn normalize_resources(result: &mut Value) -> Result<()> {
    for item in items(result)? {
        rename(item, "id", "resourceId")?;
        item["special"] = json!(item["season"] == 0 || item["extraStatus"] == "extra");
        item.as_object_mut()
            .ok_or_else(Failure::response)?
            .remove("availability");
    }
    Ok(())
}

fn normalize_source(source: &mut Value) -> Result<()> {
    rename(source, "id", "sourceId")?;
    source
        .as_object_mut()
        .ok_or_else(Failure::response)?
        .remove("username");
    Ok(())
}
