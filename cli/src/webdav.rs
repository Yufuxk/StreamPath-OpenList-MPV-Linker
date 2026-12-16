use std::{collections::BTreeSet, io::Read, time::Duration};

use percent_encoding::percent_decode_str;
use reqwest::{Method, StatusCode, blocking::Client, redirect::Policy};
use serde::Deserialize;
use url::Url;

use crate::{
    credentials,
    protocol::{Error, Result},
};

const RESPONSE_LIMIT: u64 = 4 * 1024 * 1024;
const PROPFIND_BODY: &str = "<?xml version=\"1.0\" encoding=\"utf-8\"?><d:propfind xmlns:d=\"DAV:\"><d:prop><d:resourcetype/></d:prop></d:propfind>";

pub struct Webdav {
    client: Client,
    base: Url,
    base_segments: Vec<String>,
    account: String,
    password: Option<String>,
}

pub struct Entry {
    pub name: String,
    pub directory: bool,
}

#[derive(Deserialize)]
#[serde(rename = "multistatus")]
struct MultiStatus {
    #[serde(rename = "response", default)]
    responses: Vec<DavResponse>,
}

#[derive(Deserialize)]
struct DavResponse {
    href: String,
    status: Option<String>,
    #[serde(rename = "propstat", default)]
    properties: Vec<PropertyStatus>,
}

#[derive(Deserialize)]
struct PropertyStatus {
    status: String,
    prop: Properties,
}

#[derive(Deserialize)]
struct Properties {
    resourcetype: Option<ResourceType>,
}

#[derive(Deserialize)]
struct ResourceType {
    collection: Option<Collection>,
}

#[derive(Deserialize)]
struct Collection {}

impl Webdav {
    pub fn new(url: &str, account: &str, profile: &str, timeout: Duration) -> Result<Self> {
        let password = if account.is_empty() {
            None
        } else {
            credentials::webdav_password(profile)?
        };
        Self::connect(url, account, password, timeout)
    }

    fn connect(
        url: &str,
        account: &str,
        password: Option<String>,
        timeout: Duration,
    ) -> Result<Self> {
        let mut base =
            Url::parse(url).map_err(|_| Error::invalid("url", "Invalid WebDAV base URL."))?;
        if !matches!(base.scheme(), "http" | "https")
            || base.host_str().is_none()
            || !base.username().is_empty()
            || base.password().is_some()
            || base.query().is_some()
            || base.fragment().is_some()
        {
            return Err(Error::invalid(
                "url",
                "Use an HTTP(S) base URL without credentials, query, or fragment.",
            ));
        }
        base.path_segments_mut()
            .map_err(|_| Error::invalid("url", "Invalid WebDAV base URL."))?
            .pop_if_empty()
            .push("");
        let base_segments = segments(&base)?;
        let client = Client::builder()
            .redirect(Policy::none())
            .timeout(timeout)
            .build()
            .map_err(network)?;
        Ok(Self {
            client,
            base,
            base_segments,
            account: account.to_owned(),
            password,
        })
    }

    pub fn list(&self, path: &str) -> Result<Vec<Entry>> {
        let mut url = self.base.clone();
        let mut expected = self.base_segments.clone();
        if !path.is_empty() {
            let mut components = url
                .path_segments_mut()
                .map_err(|_| Error::invalid("path", "Invalid WebDAV path."))?;
            components.pop_if_empty();
            for part in path.split('/') {
                components.push(part);
                expected.push(part.to_owned());
            }
            components.push("");
        }
        let method = Method::from_bytes(b"PROPFIND").expect("PROPFIND is a valid method token");
        let mut request = self
            .client
            .request(method, url.clone())
            .header("Depth", "1")
            .header("Content-Type", "application/xml; charset=utf-8")
            .body(PROPFIND_BODY);
        if !self.account.is_empty() {
            request = request.basic_auth(&self.account, self.password.as_deref());
        }
        let response = request.send().map_err(network)?;
        match response.status() {
            StatusCode::MULTI_STATUS => {}
            StatusCode::UNAUTHORIZED => {
                return Err(Error::new(
                    if self.password.is_some() {
                        "AUTH_FAILED"
                    } else {
                        "AUTH_REQUIRED"
                    },
                    6,
                    "WebDAV authentication failed.",
                ));
            }
            StatusCode::FORBIDDEN => {
                return Err(Error::new(
                    "PERMISSION_DENIED",
                    7,
                    "The WebDAV directory is forbidden.",
                ));
            }
            StatusCode::NOT_FOUND => {
                return Err(Error::not_found("The WebDAV directory does not exist."));
            }
            status => {
                return Err(Error::new(
                    "NETWORK_ERROR",
                    6,
                    "WebDAV did not return a directory listing.",
                )
                .with_details(serde_json::json!({"httpStatus":status.as_u16()})));
            }
        }
        let mut bytes = Vec::new();
        response
            .take(RESPONSE_LIMIT + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| {
                Error::new("NETWORK_ERROR", 6, "The WebDAV response could not be read.")
            })?;
        if bytes.len() as u64 > RESPONSE_LIMIT {
            return Err(Error::new(
                "NETWORK_ERROR",
                6,
                "The WebDAV directory response exceeds the size limit.",
            ));
        }
        let xml = std::str::from_utf8(&bytes)
            .map_err(|_| Error::new("NETWORK_ERROR", 6, "The WebDAV response is not UTF-8."))?;
        if xml.contains("<!DOCTYPE") {
            return Err(Error::new(
                "NETWORK_ERROR",
                6,
                "The WebDAV response contains a document type declaration.",
            ));
        }
        let document: MultiStatus = quick_xml::de::from_str(xml).map_err(|_| {
            Error::new(
                "NETWORK_ERROR",
                6,
                "The WebDAV directory response is invalid.",
            )
        })?;
        let mut directory_confirmed = false;
        let mut names = BTreeSet::new();
        let mut entries = Vec::new();
        for response in document.responses {
            let resolved = url.join(&response.href).map_err(|_| {
                Error::new(
                    "NETWORK_ERROR",
                    6,
                    "WebDAV returned an invalid resource address.",
                )
            })?;
            if resolved.origin() != self.base.origin()
                || !resolved.username().is_empty()
                || resolved.password().is_some()
            {
                return Err(Error::new(
                    "NETWORK_ERROR",
                    6,
                    "WebDAV returned a resource outside the configured server.",
                ));
            }
            let parts = segments(&resolved)?;
            let directory = response.directory()?;
            if parts == expected {
                directory_confirmed = directory;
                continue;
            }
            if parts.len() != expected.len() + 1 || !parts.starts_with(&expected) {
                return Err(Error::new(
                    "NETWORK_ERROR",
                    6,
                    "WebDAV returned a resource outside the requested directory.",
                ));
            }
            let name = parts.last().unwrap().clone();
            if !names.insert(name.clone()) {
                return Err(Error::new(
                    "NETWORK_ERROR",
                    6,
                    "WebDAV returned duplicate directory entries.",
                ));
            }
            entries.push(Entry { name, directory });
        }
        if !directory_confirmed {
            return Err(Error::new(
                "NETWORK_ERROR",
                6,
                "WebDAV did not confirm the requested directory.",
            ));
        }
        Ok(entries)
    }
}

impl DavResponse {
    fn directory(&self) -> Result<bool> {
        if self
            .status
            .as_deref()
            .is_some_and(|value| !successful(value))
        {
            return Err(Error::new(
                "NETWORK_ERROR",
                6,
                "A resource in the WebDAV response could not be read.",
            ));
        }
        self.properties
            .iter()
            .filter(|status| successful(&status.status))
            .find_map(|status| status.prop.resourcetype.as_ref())
            .map(|value| value.collection.is_some())
            .ok_or_else(|| Error::new("NETWORK_ERROR", 6, "WebDAV did not report a resource type."))
    }
}

fn successful(status: &str) -> bool {
    status
        .split_ascii_whitespace()
        .nth(1)
        .and_then(|value| value.parse::<u16>().ok())
        .is_some_and(|status| (200..300).contains(&status))
}

fn segments(url: &Url) -> Result<Vec<String>> {
    let mut parts: Vec<_> = url
        .path_segments()
        .ok_or_else(|| Error::new("NETWORK_ERROR", 6, "Invalid WebDAV resource path."))?
        .collect();
    if parts.last() == Some(&"") {
        parts.pop();
    }
    parts
        .into_iter()
        .map(|value| {
            let decoded = percent_decode_str(value)
                .decode_utf8()
                .map_err(|_| Error::new("NETWORK_ERROR", 6, "Invalid WebDAV path encoding."))?;
            if decoded.contains(['/', '\\', '\0', ':'])
                || matches!(decoded.as_ref(), "" | "." | "..")
            {
                return Err(Error::new(
                    "NETWORK_ERROR",
                    6,
                    "Invalid WebDAV path segment.",
                ));
            }
            Ok(decoded.into_owned())
        })
        .collect()
}

fn network(error: reqwest::Error) -> Error {
    if error.is_timeout() {
        Error::new("TIMEOUT", 5, "The WebDAV request timed out.")
    } else {
        Error::new(
            "NETWORK_ERROR",
            6,
            "Could not reach the configured WebDAV server.",
        )
    }
}
