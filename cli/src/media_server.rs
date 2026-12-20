use std::{
    io::Read,
    time::{Duration, Instant},
};

use reqwest::{Method, StatusCode, blocking::Client, redirect::Policy};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use url::Url;

use crate::{
    media_sources,
    protocol::{Error, Result},
};

const MAX_RESPONSE: u64 = 4 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct Reply {
    items: Vec<View>,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
pub struct View {
    pub id: String,
    pub name: String,
    pub collection_type: Option<String>,
}

pub struct Account {
    client: Client,
    url: Url,
    user: String,
    server: Option<String>,
    token: String,
    authorization: String,
    jellyfin: bool,
}

#[derive(Clone, Copy, clap::ValueEnum)]
pub enum StateField {
    Watched,
    Favorite,
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "PascalCase")]
pub struct UserState {
    played: bool,
    is_favorite: bool,
}

impl UserState {
    pub fn get(&self, field: StateField) -> bool {
        match field {
            StateField::Watched => self.played,
            StateField::Favorite => self.is_favorite,
        }
    }

    pub fn report(&self) -> Value {
        json!({"watched":self.played,"favorite":self.is_favorite})
    }
}

impl Account {
    pub fn connect(connection: &Value, timeout: Duration) -> Result<Self> {
        let id = connection["id"].as_str().ok_or_else(invalid)?;
        Self::from_secret(connection, &media_sources::secret(id)?, timeout)
    }

    pub fn from_secret(connection: &Value, secret: &Value, timeout: Duration) -> Result<Self> {
        let id = connection["id"].as_str().ok_or_else(invalid)?;
        let url =
            Url::parse(connection["url"].as_str().ok_or_else(invalid)?).map_err(|_| invalid())?;
        let auth = || {
            Error::new(
                "AUTH_REQUIRED",
                6,
                "Sign in to this media server connection first.",
            )
        };
        let user = secret["userId"]
            .as_str()
            .filter(|value| !value.is_empty())
            .ok_or_else(auth)?;
        let token = secret["token"]
            .as_str()
            .filter(|value| !value.is_empty())
            .ok_or_else(auth)?;
        if token
            .bytes()
            .any(|byte| byte.is_ascii_control() || byte == b'"' || byte == b'\\')
        {
            return Err(Error::integrity("The saved media server token is invalid."));
        }
        let device = format!("{:x}", Sha256::digest(id));
        let authorization = format!(
            "MediaBrowser Client=\"StreamPath CLI\", Device=\"Windows\", DeviceId=\"{}\", Version=\"{}\"",
            &device[..24],
            crate::CLI_VERSION
        );
        Ok(Self {
            client: Client::builder()
                .timeout(timeout)
                .redirect(Policy::none())
                .build()
                .map_err(|_| network())?,
            url,
            user: user.to_owned(),
            server: secret["serverId"].as_str().map(str::to_owned),
            token: token.to_owned(),
            authorization,
            jellyfin: connection["kind"] == "jellyfin",
        })
    }

    pub fn identity(&self) -> Option<String> {
        self.server
            .as_ref()
            .map(|server| format!("{server}:{}", self.user))
    }

    fn request(&self, method: Method, path: &[&str]) -> Result<reqwest::blocking::Response> {
        let mut scoped = vec!["Users", &self.user];
        scoped.extend_from_slice(path);
        self.send(method, &scoped, &[], None)
    }

    fn send(
        &self,
        method: Method,
        path: &[&str],
        query: &[(&str, &str)],
        deadline: Option<Instant>,
    ) -> Result<reqwest::blocking::Response> {
        let mut url = self.url.clone();
        url.path_segments_mut()
            .map_err(|_| invalid())?
            .pop_if_empty()
            .extend(path.iter().copied());
        let mut request = self.client.request(method, url).query(query);
        if let Some(deadline) = deadline {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(Error::new(
                    "TIMEOUT",
                    5,
                    "The media server sync exceeded its time budget.",
                ));
            }
            request = request.timeout(remaining);
        }
        let request = if self.jellyfin {
            request.header(
                "Authorization",
                format!("{}, Token=\"{}\"", self.authorization, self.token),
            )
        } else {
            request
                .header("X-Emby-Authorization", &self.authorization)
                .header("X-Emby-Token", &self.token)
        };
        let response = request.send().map_err(|_| network())?;
        match response.status() {
            StatusCode::UNAUTHORIZED => {
                return Err(Error::new(
                    "AUTH_FAILED",
                    6,
                    "The saved media server authentication was rejected.",
                ));
            }
            StatusCode::FORBIDDEN => {
                return Err(Error::new(
                    "PERMISSION_DENIED",
                    7,
                    "The media server account cannot perform this operation.",
                ));
            }
            StatusCode::NOT_FOUND => {
                return Err(Error::not_found(
                    "The media server item or endpoint is unavailable.",
                ));
            }
            status if !status.is_success() => {
                return Err(network().with_details(json!({"httpStatus":status.as_u16()})));
            }
            _ => {}
        }
        Ok(response)
    }

    pub fn verify_item(&self, item: &str, version: &str) -> Result<()> {
        let result: Value = decode(self.send(
            Method::GET,
            &["Users", &self.user, "Items", item],
            &[("Fields", "MediaSources")],
            None,
        )?)?;
        if result["Id"] != item {
            return Err(invalid());
        }
        if !version.is_empty() {
            let versions = result["MediaSources"]
                .as_array()
                .ok_or_else(|| Error::integrity("The server did not return media versions."))?;
            if !versions.iter().any(|row| row["Id"] == version) {
                return Err(Error::not_found(
                    "The fixed media server version is unavailable.",
                ));
            }
        }
        Ok(())
    }

    pub fn verified_server(&self, deadline: Instant) -> Result<&str> {
        let server = self
            .server
            .as_deref()
            .filter(|id| !id.is_empty())
            .ok_or_else(|| {
                Error::new(
                    "AUTH_REQUIRED",
                    6,
                    "Sign in again to save the server identity.",
                )
            })?;
        let user: Value =
            decode(self.send(Method::GET, &["Users", &self.user], &[], Some(deadline))?)?;
        if user["Id"] != self.user || user["ServerId"].as_str().is_some_and(|id| id != server) {
            return Err(Error::new(
                "CONFLICT",
                4,
                "The server returned a different account identity.",
            ));
        }
        Ok(server)
    }

    pub fn view_list(&self, deadline: Option<Instant>) -> Result<Vec<View>> {
        let reply: Reply =
            decode(self.send(Method::GET, &["Users", &self.user, "Views"], &[], deadline)?)?;
        Ok(reply.items)
    }

    pub fn item(&self, id: &str, deadline: Instant) -> Result<Value> {
        decode(self.send(
            Method::GET,
            &["Users", &self.user, "Items", id],
            &[],
            Some(deadline),
        )?)
    }

    pub fn items(
        &self,
        types: &str,
        parent: Option<&str>,
        recursive: bool,
        deadline: Instant,
    ) -> Result<Vec<Value>> {
        self.pages(
            &["Users", &self.user, "Items"],
            types,
            parent,
            recursive,
            deadline,
        )
    }

    pub fn playlist_members(&self, id: &str, deadline: Instant) -> Result<Vec<Value>> {
        self.pages(&["Playlists", id, "Items"], "", None, false, deadline)
    }

    fn pages(
        &self,
        path: &[&str],
        types: &str,
        parent: Option<&str>,
        recursive: bool,
        deadline: Instant,
    ) -> Result<Vec<Value>> {
        #[derive(Deserialize)]
        #[serde(rename_all = "PascalCase")]
        struct Page {
            items: Vec<Value>,
            total_record_count: usize,
        }

        let mut items = Vec::new();
        let mut expected = None;
        loop {
            let start = items.len().to_string();
            let mut query = vec![
                ("StartIndex", start.as_str()),
                ("Limit", "100"),
                ("EnableUserData", "true"),
                (
                    "Fields",
                    "ProviderIds,Overview,People,MediaSources,MediaStreams,Path,OriginalTitle,Genres,Studios,ProductionLocations,DateCreated,ParentId,OfficialRating,CommunityRating",
                ),
            ];
            if types.is_empty() {
                query.push(("UserId", &self.user));
            } else {
                query.push(("IncludeItemTypes", types));
                query.push(("Recursive", if recursive { "true" } else { "false" }));
            }
            if let Some(parent) = parent {
                query.push(("ParentId", parent));
            }
            let page: Page = decode(self.send(Method::GET, path, &query, Some(deadline))?)?;
            let total = *expected.get_or_insert(page.total_record_count);
            if page.total_record_count != total
                || items.len() + page.items.len() > total
                || page.items.is_empty() && items.len() != total
            {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The server listing changed or returned an incomplete page.",
                ));
            }
            items.extend(page.items);
            if items.len() == total {
                return Ok(items);
            }
        }
    }

    pub fn state(&self, item: &str) -> Result<UserState> {
        #[derive(Deserialize)]
        #[serde(rename_all = "PascalCase")]
        struct ItemState {
            user_data: UserState,
        }
        let result: ItemState = decode(self.request(Method::GET, &["Items", item])?)?;
        Ok(result.user_data)
    }

    pub fn set_state(&self, item: &str, field: StateField, value: bool) -> Result<()> {
        let path = match field {
            StateField::Watched => "PlayedItems",
            StateField::Favorite => "FavoriteItems",
        };
        let method = if value { Method::POST } else { Method::DELETE };
        self.request(method, &[path, item])?;
        Ok(())
    }
}

fn invalid() -> Error {
    Error::integrity("The media server connection is invalid.")
}

fn network() -> Error {
    Error::new(
        "NETWORK_ERROR",
        6,
        "The media server request could not be completed.",
    )
}

fn decode<T: serde::de::DeserializeOwned>(response: reqwest::blocking::Response) -> Result<T> {
    let mut bytes = Vec::new();
    response
        .take(MAX_RESPONSE + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| network())?;
    if bytes.len() as u64 > MAX_RESPONSE {
        return Err(Error::integrity(
            "The media server response exceeds its size limit.",
        ));
    }
    serde_json::from_slice(&bytes)
        .map_err(|_| Error::integrity("The media server returned an invalid response."))
}

pub fn views(connection: &Value, timeout: Duration) -> Result<Vec<Value>> {
    let account = Account::connect(connection, timeout)?;
    let id = connection["id"].as_str().ok_or_else(invalid)?;
    Ok(account.view_list(None)?.into_iter().map(|view| json!({"sourceId":id,"id":view.id,"name":view.name,"collectionType":view.collection_type})).collect())
}
