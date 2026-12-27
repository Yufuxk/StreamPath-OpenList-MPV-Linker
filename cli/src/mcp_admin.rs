use std::{path::Path, time::Duration};

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use crate::{
    app, backup, catalog, config_tx,
    mcp_contract::{
        Invocation, Proposal, Review,
        administration::{AccountField, Administration},
    },
    mcp_policy::{Autonomy, Risk, Route},
    mcp_write::{export_path, policy, unsupported, validate_review},
    protocol::{Error, Response, Result, request_id},
    secrets,
    source::{self, MediaKind, SourceKind, Spec},
    store::{Root, create_file, read_bounded, revision, shown_path},
};

fn empty(root: &Root) -> Result<()> {
    if root.path.read_dir()?.next().transpose()?.is_some() {
        return Err(Error::invalid(
            "dataDir",
            "Select an existing empty directory for initialization.",
        ));
    }
    Ok(())
}

pub(crate) fn review(
    root: &Root,
    timeout: Duration,
    proposal: &Proposal,
    command: &Administration,
) -> Result<Review> {
    build_review(root, timeout, proposal, command, None)
}

fn build_review(
    root: &Root,
    timeout: Duration,
    proposal: &Proposal,
    command: &Administration,
    prepared: Option<(&Response, &[u8])>,
) -> Result<Review> {
    let route = proposal.route;
    let valid = match command {
        Administration::Initialize
        | Administration::Recover
        | Administration::PrepareRestore { .. }
        | Administration::Restore { .. }
        | Administration::SyncSource { .. } => route == Route::OfflineExclusive,
        Administration::Desktop { .. } | Administration::SetAccount { .. } => {
            route == Route::Direct
        }
        Administration::ExportLibrary { .. } => route == Route::FileOnly,
        _ => matches!(route, Route::OnlineOnly | Route::OfflineExclusive),
    };
    if !valid {
        return Err(unsupported());
    }
    let initializing = matches!(command, Administration::Initialize);
    let recovery = matches!(command, Administration::Recover);
    let (language, autonomy) = if initializing || recovery {
        let current = if recovery {
            let data = read_bounded(&root.config_path(), crate::store::CONFIG_LIMIT)?;
            serde_json::from_slice(data.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&data))
                .map_err(|_| Error::integrity("The current recovery configuration is invalid."))?
        } else {
            Value::Null
        };
        (
            current["language"].as_str().unwrap_or("zh-CN").to_owned(),
            Autonomy::ConfirmAllWrites,
        )
    } else {
        policy(&root.read_config()?)?
    };
    let (root_id, head) = if initializing {
        empty(root)?;
        (String::new(), 0)
    } else {
        let db = root.catalog(timeout)?;
        let head = revision(&db)?
            .ok_or_else(|| Error::new("ADOPTION_REQUIRED", 8, "This root has no CLI revision."))?;
        (request_id(root.marker()?["rootId"].as_str())?, head)
    };
    let (kind, risk, visible, binding) = match command {
        Administration::Initialize => (
            "root.initialize",
            Risk::High,
            json!({"existingDirectory":root.display(),"empty":true}),
            Value::Null,
        ),
        Administration::AddSource { .. } => {
            let spec = source_spec(command)?;
            let detail = if let Some(path) = &spec.path {
                json!({"type":"local","name":spec.name,"path":source::canonical_directory(path)?})
            } else {
                json!({"type":"webdav","name":spec.name,"url":source::validated_url(spec.url.as_deref().expect("validated address"))?,"username":spec.username})
            };
            ("source.add", Risk::LowRiskWrite, detail, Value::Null)
        }
        Administration::AddRoot {
            source_id,
            path,
            name,
            kind,
        } => {
            source::nonempty(name, "name")?;
            media_kind(kind)?;
            let source = source::get(root, source_id)?.data;
            (
                "root.add",
                Risk::LowRiskWrite,
                json!({"sourceId":source_id,"name":name,"path":source::logical_path(path)?,"type":kind}),
                source,
            )
        }
        Administration::SyncSource { source_id } => {
            let source = source::get(root, source_id)?.data;
            if source["enabled"] != true
                || !crate::media_sources::server_kind(source["kind"].as_str().unwrap_or_default())
            {
                return Err(Error::invalid(
                    "sourceId",
                    "Select an enabled Jellyfin or Emby source.",
                ));
            }
            ("source.sync", Risk::BatchWrite, source.clone(), source)
        }
        Administration::SetAccount {
            source_id,
            resource_id,
            field,
            value,
        } => {
            let source = source::get(root, source_id)?.data;
            let state = source::account_state(
                root,
                timeout,
                source_id,
                *resource_id,
                Some((state_field(*field), *value, true)),
            )?
            .data;
            (
                "source.account-set",
                Risk::BatchWrite,
                json!({"source":source,"resourceId":resource_id,"field":field,"value":value,"current":state}),
                source,
            )
        }
        Administration::SetCredential { scope } => {
            secrets::writable_target(root, scope)?;
            let secret_state = secrets::status(root, scope)?.data;
            let source = if scope == secrets::TMDB_SCOPE {
                json!({"kind":"tmdb"})
            } else {
                source::get(root, scope)?.data
            };
            (
                "secret.set",
                Risk::High,
                json!({"source":source,"credential":secret_state}),
                source,
            )
        }
        Administration::ExportLibrary {
            source_id,
            root_id,
            file,
        } => {
            let local;
            let (response, contents) = match prepared {
                Some(value) => value,
                None => {
                    let file = export_path(root, file)?;
                    local = catalog::prepare_export(
                        root,
                        timeout,
                        source_id.as_deref(),
                        *root_id,
                        &file,
                    )?;
                    (&local.0, local.1.as_slice())
                }
            };
            (
                "library.export",
                Risk::LowRiskWrite,
                json!({"sourceId":source_id,"scanRootId":root_id,"output":response.data,"revision":response.revision}),
                json!(digest(contents)),
            )
        }
        Administration::CreateBackup { file } => (
            "backup.create",
            Risk::BatchWrite,
            json!({"file":shown_path(&export_path(root, file)?),"contains":"catalog and configuration"}),
            Value::Null,
        ),
        Administration::Checkpoint { name } => (
            "history.checkpoint",
            Risk::LowRiskWrite,
            json!({"name":name,"directory":shown_path(&root.control().join("checkpoints"))}),
            Value::Null,
        ),
        Administration::PrepareRestore { file } => {
            let adjusted;
            let preview = if let Some((preview, _)) = prepared {
                preview
            } else {
                adjusted = backup::plan_restore_checked(
                    root,
                    timeout,
                    require_absolute(file)?,
                    true,
                    true,
                    None,
                )?;
                &adjusted
            };
            let mut impact = preview.data.clone();
            impact
                .as_object_mut()
                .expect("restore preview")
                .remove("expiresAtEpochSeconds");
            ("backup.prepare-restore", Risk::High, impact, Value::Null)
        }
        Administration::Restore { plan_id } => {
            let id = request_id(Some(plan_id))?;
            let plan = backup::get_plan(root, timeout, &id)?
                .ok_or_else(|| Error::not_found("The restore plan does not exist."))?;
            if plan.data["appliedRevision"].is_number() || plan.revision != Some(head) {
                return Err(Error::new(
                    "CONFLICT",
                    4,
                    "The restore plan is stale or already applied.",
                ));
            }
            let mut impact = plan.data;
            let hash = impact
                .as_object_mut()
                .expect("restore plan")
                .remove("confirmationDigest");
            ("backup.restore", Risk::High, impact, json!(hash))
        }
        Administration::Recover => {
            let credential = root.control().join("credential-recovery.json");
            let (file, check) = if credential.exists() {
                (credential, secrets::recover(root, timeout, false)?)
            } else {
                (
                    root.control().join("recovery.json"),
                    config_tx::recovery_checked(root, timeout, false, true)?,
                )
            };
            if check.data["state"] != "recovery_required" {
                return Err(Error::invalid(
                    "dataDir",
                    "There is no verified interrupted write to recover.",
                ));
            }
            (
                "recover.run",
                Risk::High,
                check.data,
                json!(digest(&read_bounded(&file, config_tx::JOURNAL_LIMIT)?)),
            )
        }
        Administration::Desktop {
            action,
            executable,
            pid,
        } => {
            let target = app::mcp_desktop(root, executable, *action, *pid, timeout, false)?.data;
            ("app.control", Risk::High, target, Value::Null)
        }
    };
    let dir = root.display();
    let proof = json!([
        dir, root_id, head, language, autonomy, proposal, kind, risk, visible, binding
    ]);
    let public = redact(visible);
    Ok(Review {
        data_dir: dir,
        root_id,
        revision: head,
        language,
        autonomy,
        route,
        risk,
        kind: kind.into(),
        impact: public,
        binding: digest(proof.to_string().as_bytes()),
    })
}

fn require_absolute(path: &Path) -> Result<&Path> {
    if path.is_absolute() {
        Ok(path)
    } else {
        Err(Error::invalid("file", "Specify an absolute file path."))
    }
}

fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn media_kind(kind: &str) -> Result<MediaKind> {
    match kind {
        "movie" => Ok(MediaKind::Movie),
        "tv" => Ok(MediaKind::Tv),
        "mixed" => Ok(MediaKind::Mixed),
        _ => Err(Error::invalid("kind", "Select movie, tv or mixed.")),
    }
}

fn source_spec(command: &Administration) -> Result<Spec> {
    let Administration::AddSource {
        kind,
        name,
        path,
        url,
        username,
    } = command
    else {
        return Err(unsupported());
    };
    let kind = match (kind.as_str(), path, url, username) {
        ("local", Some(_), None, None) => SourceKind::Local,
        ("webdav", None, Some(_), _) => SourceKind::Webdav,
        _ => {
            return Err(Error::invalid(
                "kind",
                "Specify a directory for local or a URL and optional username for WebDAV.",
            ));
        }
    };
    source::nonempty(name, "name")?;
    Ok(Spec {
        kind,
        name: name.clone(),
        path: path.clone(),
        url: url.clone(),
        username: username.clone(),
    })
}

pub(crate) fn redact(mut value: Value) -> Value {
    fn scrub(value: &mut Value) {
        match value {
            Value::Object(map) => {
                map.retain(|key, _| {
                    !matches!(
                        key.to_ascii_lowercase().as_str(),
                        "password"
                            | "token"
                            | "apikey"
                            | "accesstoken"
                            | "userdata"
                            | "username"
                            | "authorization"
                            | "protected"
                    )
                });
                for value in map.values_mut() {
                    scrub(value);
                }
            }
            Value::Array(items) => items.iter_mut().for_each(scrub),
            _ => {}
        }
    }
    scrub(&mut value);
    value
}

fn state_field(field: AccountField) -> crate::media_server::StateField {
    match field {
        AccountField::Watched => crate::media_server::StateField::Watched,
        AccountField::Favorite => crate::media_server::StateField::Favorite,
    }
}

pub(crate) fn execute(
    root: &Root,
    timeout: Duration,
    id: &str,
    invocation: &Invocation,
    command: &Administration,
) -> Result<Response> {
    if let Administration::ExportLibrary {
        source_id,
        root_id,
        file,
    } = command
    {
        let output = export_path(root, file)?;
        let (response, bytes) =
            catalog::prepare_export(root, timeout, source_id.as_deref(), *root_id, &output)?;
        validate_review(
            build_review(
                root,
                timeout,
                &invocation.proposal,
                command,
                Some((&response, &bytes)),
            )?,
            invocation,
        )?;
        create_file(&output, &bytes)?;
        return Ok(response);
    }
    if let Administration::PrepareRestore { file } = command {
        let check = |response: &Response| {
            validate_review(
                build_review(
                    root,
                    timeout,
                    &invocation.proposal,
                    command,
                    Some((response, &[])),
                )?,
                invocation,
            )
            .map(|_| ())
        };
        return backup::plan_restore_checked(
            root,
            timeout,
            require_absolute(file)?,
            false,
            true,
            Some(&check),
        );
    }
    let review = validate_review(
        review(root, timeout, &invocation.proposal, command)?,
        invocation,
    )?;
    let verify_snapshot = || {
        validate_review(
            self::review(root, timeout, &invocation.proposal, command)?,
            invocation,
        )
        .map(|_| ())
    };
    let mut result = match command {
        Administration::Initialize => Response {
            status: "committed",
            revision: Some(0),
            gui_sync: "offline",
            ..Response::item(crate::store::initialize(&root.path, id)?)
        },
        Administration::AddSource { .. } => source::add(root, timeout, source_spec(command)?, id)?,
        Administration::AddRoot {
            source_id,
            path,
            name,
            kind,
        } => source::add_root(root, timeout, source_id, path, name, media_kind(kind)?, id)?,
        Administration::SyncSource { source_id } => {
            crate::server_sync::sync(root, timeout, source_id, id)?
        }
        Administration::SetAccount {
            source_id,
            resource_id,
            field,
            value,
        } => source::account_state_guarded(
            root,
            timeout,
            source_id,
            *resource_id,
            (state_field(*field), *value, false),
            &review.impact["current"],
        )?,
        Administration::CreateBackup { file } => backup::create_checked(
            root,
            timeout,
            &export_path(root, file)?,
            Some(&verify_snapshot),
        )?,
        Administration::Checkpoint { name } => {
            backup::checkpoint_checked(root, timeout, name, Some(&verify_snapshot))?
        }
        Administration::Restore { plan_id } => {
            let plan_id = request_id(Some(plan_id))?;
            let plan = backup::get_plan(root, timeout, &plan_id)?
                .ok_or_else(|| Error::not_found("The restore plan does not exist."))?;
            backup::apply_plan_checked(
                root,
                timeout,
                &plan_id,
                plan.data["confirmationDigest"].as_str(),
                id,
                true,
            )?
            .ok_or_else(unsupported)?
        }
        Administration::Recover => {
            if root.control().join("credential-recovery.json").exists() {
                secrets::recover(root, timeout, true)?
            } else {
                config_tx::recovery_checked(root, timeout, true, true)?
            }
        }
        Administration::Desktop {
            action,
            executable,
            pid,
        } => app::mcp_desktop(root, executable, *action, *pid, timeout, true)?,
        _ => return Err(unsupported()),
    };
    result.data = redact(result.data);
    Ok(result)
}

pub(crate) fn credential(
    root: &Root,
    timeout: Duration,
    id: &str,
    invocation: Invocation,
    scope: &str,
) -> Result<Response> {
    #[cfg(windows)]
    {
        let command = Administration::SetCredential {
            scope: scope.to_owned(),
        };
        let review = validate_review(
            review(root, timeout, &invocation.proposal, &command)?,
            &invocation,
        )?;
        let endpoint = review.impact["source"]["url"].as_str().unwrap_or("TMDB");
        let mut secret =
            crate::mcp_credential_window::read(&review.language, &format!("{scope}\n{endpoint}"))?;
        let result = (|| {
            validate_review(
                self::review(root, timeout, &invocation.proposal, &command)?,
                &invocation,
            )?;
            match invocation.proposal.route {
                Route::OnlineOnly => {
                    let sealed = secrets::seal(&secret)?;
                    crate::gui_bridge::forward(
                        Err(Error::busy(
                            "Online credential updates require the selected desktop bridge.",
                        )),
                        root,
                        id,
                        timeout,
                        || Ok(crate::gui_bridge::Action::McpCredential { invocation, sealed }),
                    )
                }
                Route::OfflineExclusive => {
                    let owned = root.claim_exclusive()?;
                    validate_review(
                        self::review(&owned, timeout, &invocation.proposal, &command)?,
                        &invocation,
                    )?;
                    secrets::edit(&owned, timeout, scope, id, &secret)
                }
                _ => Err(unsupported()),
            }
        })();
        secret.fill(0);
        result
    }
    #[cfg(not(windows))]
    {
        let _ = (root, timeout, id, invocation, scope);
        Err(unsupported())
    }
}

#[cfg(windows)]
pub(crate) fn credential_online(
    root: &Root,
    timeout: Duration,
    id: &str,
    invocation: &Invocation,
    sealed: &str,
) -> Result<Response> {
    let crate::mcp_contract::Operation::Manage {
        command: command @ Administration::SetCredential { scope },
    } = &invocation.proposal.operation
    else {
        return Err(unsupported());
    };
    if invocation.proposal.route != Route::OnlineOnly {
        return Err(unsupported());
    }
    validate_review(
        review(root, timeout, &invocation.proposal, command)?,
        invocation,
    )?;
    secrets::apply_protected(root, timeout, scope, id, sealed)
}
