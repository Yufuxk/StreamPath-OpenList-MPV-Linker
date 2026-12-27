use std::{
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

use rmcp::{
    RoleServer,
    model::{
        CallToolResponse, CallToolResult, ElicitRequest, ElicitRequestParams, ElicitResult,
        ElicitationAction, ElicitationSchema, InputRequest, InputRequiredResult, InputResponses,
    },
    service::RequestContext,
};
use serde_json::{Value, json};
use tokio::sync::Mutex;

use crate::{
    cli::{self, Failure, Result},
    mcp_contract::{Invocation, Operation, Proposal, Review},
    mcp_policy::Route,
    native_confirmation,
};

const WINDOW: Duration = Duration::from_secs(60);
const RESPONSE: &str = "userApproval";

#[derive(Default)]
pub struct ApprovalBroker {
    pending: Mutex<Option<Pending>>,
    interactive: Mutex<()>,
}

struct Pending {
    id: String,
    expires: Instant,
    data_dir: PathBuf,
    proposal: Proposal,
    review: Review,
}

impl ApprovalBroker {
    pub async fn submit(
        &self,
        spc: &Path,
        data_dir: &Path,
        proposal: Proposal,
        state: Option<String>,
        responses: Option<InputResponses>,
        context: RequestContext<RoleServer>,
    ) -> CallToolResponse {
        match self
            .authorize(spc, data_dir, proposal, (state, responses), context)
            .await
        {
            Ok(result) => result,
            Err(error) => error.tool_result().into(),
        }
    }

    async fn authorize(
        &self,
        spc: &Path,
        data_dir: &Path,
        proposal: Proposal,
        continuation: (Option<String>, Option<InputResponses>),
        context: RequestContext<RoleServer>,
    ) -> Result<CallToolResponse> {
        if !data_dir.is_absolute() {
            return Err(Failure::invalid(
                "dataDir must be an absolute StreamPath data directory.",
            ));
        }
        let (state, responses) = continuation;
        if state.is_some() || responses.is_some() {
            let mut slot = self.pending.lock().await;
            let pending = slot
                .as_ref()
                .filter(|pending| Some(pending.id.as_str()) == state.as_deref())
                .ok_or_else(unavailable)?;
            if pending.expires <= Instant::now() {
                *slot = None;
                return Err(Failure::new(
                    "APPROVAL_EXPIRED",
                    "The confirmation expired. Review the operation again.",
                ));
            }
            let pending = slot.take().expect("matched an outstanding confirmation");
            drop(slot);
            if pending.data_dir != data_dir || pending.proposal != proposal {
                return Err(Failure::new(
                    "MCP_REVIEW_CHANGED",
                    "The request no longer matches the review shown to the user.",
                ));
            }
            let response = responses
                .as_ref()
                .and_then(|responses| responses.get(RESPONSE))
                .ok_or_else(unavailable)?;
            decision(serde_json::from_value(response.clone()).map_err(|_| unavailable())?)?;
            return execute(spc, data_dir, proposal, pending.review, true, &context).await;
        }

        if context.ct.is_cancelled() {
            return Err(cancelled());
        }
        cli::version(spc).await?;
        let reply = cli::guarded(spc, data_dir, "inspect", &proposal, None).await?;
        let review: Review = serde_json::from_value(reply.data).map_err(|_| Failure::response())?;
        if !review.needs_confirmation() {
            return execute(spc, data_dir, proposal, review, false, &context).await;
        }
        let _interactive = self.interactive.try_lock().map_err(|_| busy())?;
        let peer = context.peer.peer_info();
        let capabilities = context
            .meta
            .client_capabilities()
            .or_else(|| peer.as_deref().map(|info| info.capabilities.clone()));
        let supports_form = capabilities
            .as_ref()
            .and_then(|value| value.elicitation.as_ref())
            .is_some_and(|capability| capability.supports_form());
        let modern = context
            .meta
            .protocol_version()
            .or_else(|| peer.map(|info| info.protocol_version.clone()))
            .is_some_and(|protocol| !protocol.has_initialize());
        let prompt = Prompt::new(&review, &proposal.operation)?;
        if supports_form && modern {
            let mut slot = self.pending.lock().await;
            if slot
                .as_ref()
                .is_some_and(|pending| pending.expires > Instant::now())
            {
                return Err(busy());
            }
            let id = uuid::Uuid::new_v4().to_string();
            let request = ElicitRequest::new(prompt.request());
            *slot = Some(Pending {
                id: id.clone(),
                expires: Instant::now() + WINDOW,
                data_dir: data_dir.to_owned(),
                proposal,
                review,
            });
            return Ok(InputRequiredResult::new(
                Some([(RESPONSE.into(), InputRequest::Elicitation(request))].into()),
                Some(id),
            )
            .into());
        }
        if supports_form {
            let result = tokio::select! {
                biased;
                _ = context.ct.cancelled() => return Err(cancelled()),
                result = tokio::time::timeout(WINDOW, context.peer.create_elicitation(prompt.request())) => result,
            };
            let response = result
                .map_err(|_| {
                    Failure::new(
                        "APPROVAL_EXPIRED",
                        "The confirmation expired. Review the operation again.",
                    )
                })?
                .map_err(|_| unavailable())?;
            decision(response)?;
        } else {
            tokio::select! {
                biased;
                _ = context.ct.cancelled() => return Err(cancelled()),
                result = native_confirmation::ask(prompt, WINDOW) => result?,
            }
        }
        execute(spc, data_dir, proposal, review, true, &context).await
    }
}

async fn execute(
    spc: &Path,
    data_dir: &Path,
    proposal: Proposal,
    review: Review,
    user_confirmed: bool,
    context: &RequestContext<RoleServer>,
) -> Result<CallToolResponse> {
    let request_id = uuid::Uuid::new_v4().to_string();
    let invocation = Invocation {
        proposal,
        binding: review.binding,
        user_confirmed,
    };
    let result = tokio::select! {
        biased;
        _ = context.ct.cancelled() => return Err(cancelled()),
        response = cli::guarded_execution(spc, data_dir, &invocation, &request_id) => response,
    };
    let (mut answer, result) = match result {
        Ok(reply) => {
            let committed = (reply.status == "committed").then(|| reply.data.clone());
            (
                json!({"status":reply.status,"data":reply.data,"requestId":reply.request_id,
                "revision":reply.revision,"commitId":reply.commit_id,"guiSync":reply.gui_sync,"warnings":reply.warnings}),
                committed,
            )
        }
        Err(error)
            if matches!(
                error.code(),
                "COMMIT_UNKNOWN" | "CLI_TIMEOUT" | "CLI_INVALID_RESPONSE"
            ) =>
        {
            if let Operation::Manage { command } = &invocation.proposal.operation {
                use crate::mcp_contract::administration::Administration;
                match command {
                    Administration::Desktop { .. } | Administration::Initialize => return Err(unknown(&request_id,"get_context")),
                    Administration::Recover => return Err(unknown(&request_id,"inspect_recovery")),
                    Administration::CreateBackup { file } => return Err(unknown(&request_id,"inspect_recovery").with_details(json!({"requestId":request_id,"nextTool":"inspect_recovery","query":{"view":"verify","file":file}}))),
                    Administration::ExportLibrary { file, .. } => return Err(Failure::new("COMMIT_UNKNOWN","Verify the selected export file before requesting another export.").with_details(json!({"file":file,"requestId":request_id}))),
                    Administration::SetAccount { source_id, resource_id, .. } => return Err(remote_unknown(source_id,*resource_id)),
                    _ => {}
                }
            }
            if invocation.proposal.operation.is_task() {
                let job_id = invocation.proposal.operation.job_id(&request_id);
                return match cli::query(spc, &["task", "get", job_id], Some(data_dir)).await {
                    Ok(job) => Ok(CallToolResult::structured(
                        json!({"status":"observed","requestId":request_id,"jobId":job_id,"data":job.data}),
                    )
                    .into()),
                    Err(_) => Err(unknown(&request_id, "get_tasks").with_details(json!({"jobId":job_id,"requestId":request_id,"nextTool":"get_tasks"}))),
                };
            }
            match cli::query(spc, &["request", "get", &request_id], Some(data_dir)).await {
                Ok(receipt) => (
                    json!({"status":"committed","requestId":request_id,"data":receipt.data["result"],
                    "revision":receipt.revision,"commitId":receipt.commit_id,"receiptRecovered":true,"guiSync":{"state":"unknown"}}),
                    Some(receipt.data["result"].clone()),
                ),
                Err(_) => return Err(unknown(&request_id, "get_receipt")),
            }
        }
        Err(error) if invocation.proposal.operation.is_task() => return Err(error.with_details(json!({
            "requestId":request_id,"jobId":invocation.proposal.operation.job_id(&request_id),"nextTool":"get_tasks"
        }))),
        Err(error) if error.code()=="REMOTE_STATE_UNKNOWN" => {
            if let Operation::Manage { command:crate::mcp_contract::administration::Administration::SetAccount { source_id,resource_id,.. } } = &invocation.proposal.operation {
                return Err(remote_unknown(source_id,*resource_id));
            }
            return Err(error);
        }
        Err(error) => return Err(error),
    };
    if let Some(result) = result
        && let Some(playlist_id) = result["playlistId"].as_str()
    {
        let read_back = match cli::query(
            spc,
            &["playlist", "get", playlist_id, "--limit", "20"],
            Some(data_dir),
        )
        .await
        {
            Ok(reply) => json!({"state":"present","data":reply.data}),
            Err(error) if error.code() == "NOT_FOUND" => {
                json!({"state":"missing","playlistId":playlist_id})
            }
            Err(error) => {
                json!({"state":"unavailable","playlistId":playlist_id,"code":error.code()})
            }
        };
        answer["readBack"] = read_back;
    }
    Ok(CallToolResult::structured(answer).into())
}

fn unknown(request_id: &str, tool: &str) -> Failure {
    Failure::new("COMMIT_UNKNOWN", "The operation outcome could not be verified. Check the original ID before taking any further action.")
        .with_details(json!({"requestId":request_id,"nextTool":tool}))
}

fn remote_unknown(source_id: &str, resource_id: i64) -> Failure {
    Failure::new("REMOTE_STATE_UNKNOWN", "Read this resource's account state before attempting another write.")
        .with_details(json!({"nextTool":"inspect_source","query":{"view":"account_state","sourceId":source_id,"resourceId":resource_id}}))
}

fn decision(response: ElicitResult) -> Result<()> {
    match response.action {
        ElicitationAction::Accept if response.content == Some(json!({"approve":true})) => Ok(()),
        ElicitationAction::Accept if response.content != Some(json!({"approve":false})) => {
            Err(unavailable())
        }
        ElicitationAction::Decline | ElicitationAction::Accept => Err(Failure::new(
            "APPROVAL_DECLINED",
            "The user did not authorize the operation.",
        )),
        ElicitationAction::Cancel => Err(cancelled()),
        _ => Err(unavailable()),
    }
}

pub(crate) fn cancelled() -> Failure {
    Failure::new("APPROVAL_CANCELLED", "The confirmation was cancelled.")
}

fn busy() -> Failure {
    Failure::new(
        "APPROVAL_BUSY",
        "A confirmation is already waiting in this client session.",
    )
}

fn unavailable() -> Failure {
    Failure::new(
        "APPROVAL_UNAVAILABLE",
        "A valid user confirmation was not received.",
    )
}

pub(crate) struct Prompt {
    pub title: &'static str,
    pub body: String,
    pub approve: &'static str,
    pub cancel: &'static str,
}

impl Prompt {
    fn request(&self) -> ElicitRequestParams {
        let schema: ElicitationSchema = serde_json::from_value(json!({"type":"object","properties":{
            "approve":{"type":"boolean","title":self.approve,"description":self.title}},"required":["approve"]}))
            .expect("fixed form schema");
        ElicitRequestParams::FormElicitationParams {
            meta: None,
            message: self.body.clone(),
            requested_schema: schema,
        }
    }

    fn new(review: &Review, operation: &Operation) -> Result<Self> {
        let language = match review.language.as_str() {
            "zh-TW" => 1,
            "ja" => 2,
            "en" => 3,
            _ => 0,
        };
        let text = |terms: [&'static str; 4]| terms[language];
        let title = text([
            "StreamPath MCP 操作确认",
            "StreamPath MCP 作業確認",
            "StreamPath MCP 操作の確認",
            "StreamPath MCP confirmation",
        ]);
        let approve = text([
            "授权本次操作",
            "授權本次作業",
            "この操作を許可",
            "Approve this operation",
        ]);
        let cancel = text(["取消", "取消", "キャンセル", "Cancel"]);
        let route = if review.route == Route::Direct {
            text([
                "使用已核对的桌面实例或服务器账号。",
                "使用已核對的桌面執行個體或伺服器帳號。",
                "確認済みのデスクトップまたはサーバーアカウントを使用します。",
                "Uses the reviewed desktop instance or server account.",
            ])
        } else if review.route == Route::TaskSignal {
            text([
                "向现有任务请求在安全边界取消。",
                "向現有工作要求在安全邊界取消。",
                "安全な境界で既存タスクの中止を要求します。",
                "Requests cancellation at a safe boundary.",
            ])
        } else if review.route == Route::FileOnly {
            text([
                "仅写入指定的新导出文件。",
                "僅寫入指定的新匯出檔案。",
                "指定した新規ファイルにのみ保存します。",
                "Writes only the specified new export file.",
            ])
        } else if review.route == Route::OfflineExclusive {
            text([
                "离线独占，操作期间同一数据根的 GUI 可能无法启动。",
                "離線獨佔，作業期間同一資料根的 GUI 可能無法啟動。",
                "オフラインで排他実行します。処理中は同じデータルートの GUI を起動できない場合があります。",
                "Exclusive offline access may prevent the desktop from opening this data directory during the operation.",
            ])
        } else {
            text([
                "仅通过正在运行的桌面桥接执行。",
                "僅透過執行中的桌面橋接執行。",
                "起動中のデスクトップブリッジ経由で実行します。",
                "Runs through the existing desktop bridge only.",
            ])
        };
        let action = if matches!(operation, Operation::ScanRoot { .. }) {
            text([
                "扫描可能新增、更新或标记目录资源缺失；已提交批次可在历史中申请撤销。",
                "掃描可能新增、更新或標記目錄資源遺失；已提交批次可在歷程中申請復原。",
                "カタログに項目を追加・更新し、見つからない項目を記録します。適用済みバッチは履歴から取り消しを申請できます。",
                "The scan may add, update or mark catalog resources as missing. Published batches can be reviewed for undo in change history.",
            ])
        } else if matches!(
            operation,
            Operation::SavePlaylistPlan { .. } | Operation::PrepareRevert { .. }
        ) {
            text([
                "仅保存计划，此步不修改片单。",
                "僅儲存計畫，這一步不修改片單。",
                "計画のみを保存します。この操作ではリストを変更しません。",
                "Saves the plan without changing the playlist.",
            ])
        } else {
            text([
                "提交片单变更；可从变更历史申请撤销。",
                "提交片單變更；可從變更歷程申請復原。",
                "プレイリストの変更を適用します。変更履歴から取り消しを申請できます。",
                "Commits the playlist change. An inverse plan can be requested from change history.",
            ])
        };
        let operation_label = match review.kind.as_str() {
            "playlist.create" => text([
                "创建片单",
                "建立片單",
                "プレイリストを作成",
                "Create playlist",
            ]),
            "playlist.rename" => text([
                "重命名片单",
                "重新命名片單",
                "プレイリスト名を変更",
                "Rename playlist",
            ]),
            "playlist.reorder" => text([
                "重排片单",
                "重新排列片單",
                "プレイリストを並べ替え",
                "Reorder playlist",
            ]),
            "playlist.delete" => text([
                "删除片单",
                "刪除片單",
                "プレイリストを削除",
                "Delete playlist",
            ]),
            "playlist.export" => text([
                "导出片单",
                "匯出片單",
                "プレイリストをエクスポート",
                "Export playlist",
            ]),
            "history.revert" => text([
                "撤销片单变更",
                "復原片單變更",
                "プレイリストの変更を取り消す",
                "Reverse playlist change",
            ]),
            "library.scrape" => text([
                "刮削影视目录",
                "刮削影視目錄",
                "メタデータを取得",
                "Scrape media library",
            ]),
            "task.cancel" => text([
                "请求取消任务",
                "要求取消工作",
                "タスクの中止を要求",
                "Request task cancellation",
            ]),
            "task.resume" => text(["续跑任务", "繼續工作", "タスクを再開", "Resume task"]),
            "library.scan.revert" => text([
                "撤销扫描批次",
                "復原掃描批次",
                "スキャン結果を取り消す",
                "Reverse scan batches",
            ]),
            "metadata.manual-create" => text([
                "手工建立作品",
                "手動建立作品",
                "作品を手動登録",
                "Create a manual work",
            ]),
            "metadata.confirm"
            | "metadata.correct"
            | "metadata.confirm-revert"
            | "metadata.correct-revert" => text([
                "修改元数据和绑定",
                "修改中繼資料與繫結",
                "作品情報と紐付けを変更",
                "Change metadata and bindings",
            ]),
            "favorite.update" | "favorite.revert" | "collection.update" | "collection.revert"
            | "relation.update" | "relation.revert" => text([
                "修改收藏、合集或关系",
                "修改收藏、合集或關係",
                "お気に入り・コレクション・関連作品を変更",
                "Change favorites, collections or relationships",
            ]),
            "library.scan" => text([
                "扫描影视目录",
                "掃描影視目錄",
                "ライブラリをスキャン",
                "Scan media library",
            ]),
            "root.initialize" => text([
                "初始化空数据目录",
                "初始化空資料夾",
                "空のデータフォルダーを初期化",
                "Initialize an empty data directory",
            ]),
            "config.update" | "config.revert" => text([
                "修改受管设置",
                "修改受管理設定",
                "管理対象の設定を変更",
                "Change managed settings",
            ]),
            "root.add" | "root.update" | "root.revert" => text([
                "修改扫描根",
                "修改掃描根",
                "スキャンルートを変更",
                "Change scan root",
            ]),
            "source.add" | "source.create" | "source.update" | "source.revert" => text([
                "修改媒体来源",
                "修改媒體來源",
                "メディアソースを変更",
                "Change media source",
            ]),
            "source.sync" => text([
                "同步服务器片库",
                "同步伺服器片庫",
                "サーバーライブラリを同期",
                "Sync server library",
            ]),
            "source.account-set" => text([
                "修改服务器账号状态",
                "修改伺服器帳號狀態",
                "サーバーアカウントの状態を変更",
                "Change server account state",
            ]),
            "secret.set" => text([
                "保存本机凭据",
                "儲存本機憑證",
                "ローカル認証情報を保存",
                "Store local credential",
            ]),
            "library.export" => text([
                "导出目录清单",
                "匯出目錄清單",
                "カタログ一覧を出力",
                "Export catalog inventory",
            ]),
            "history.checkpoint" | "backup.create" => text([
                "保存数据快照",
                "儲存資料快照",
                "データスナップショットを保存",
                "Save data snapshot",
            ]),
            "backup.prepare-restore" | "backup.restore" => text([
                "备份恢复",
                "備份還原",
                "バックアップの復元",
                "Restore a backup",
            ]),
            "recover.run" => text([
                "处理未完成写入",
                "處理未完成寫入",
                "中断された書き込みを復旧",
                "Recover an interrupted write",
            ]),
            "app.control" => text([
                "控制桌面程序",
                "控制桌面程式",
                "デスクトップを操作",
                "Control the desktop",
            ]),
            _ => return Err(Failure::response()),
        };
        let before = &review.impact["before"];
        let after = &review.impact["after"];
        let root = printable(&review.data_dir);
        let header = format!(
            "{title}\n{operation_label}\n\n{}  {root}\n{}  {}\n\n",
            text([
                "数据目录",
                "資料目錄",
                "データディレクトリ",
                "Data directory"
            ]),
            text([
                "目录修订",
                "目錄修訂",
                "カタログのリビジョン",
                "Catalog revision"
            ]),
            review.revision
        );
        let body = if review.kind == "playlist.export" {
            format!(
                "{header}{}  {}\n{}  {}\n{}  {}\n\n{route}",
                text(["片单标识", "片單識別碼", "プレイリスト ID", "Playlist ID"]),
                printable(review.impact["playlistId"].as_str().unwrap_or("–")),
                text(["导出文件", "匯出檔案", "出力ファイル", "Export file"]),
                printable(review.impact["file"].as_str().unwrap_or("–")),
                text(["条目数", "項目數", "項目数", "Entries"]),
                review.impact["itemCount"]
            )
        } else if matches!(operation, Operation::ScanRoot { .. }) {
            format!(
                "{header}{}  {} · {} (#{})\n{}  {}\n{}  {}\n{}  {}\n\n{action}\n{route}",
                text(["扫描根", "掃描根", "スキャン対象", "Scan root"]),
                printable(review.impact["name"].as_str().unwrap_or("")),
                printable(review.impact["path"].as_str().unwrap_or("")),
                review.impact["scanRootId"],
                text(["来源 ID", "來源 ID", "ソース ID", "Source ID"]),
                printable(review.impact["sourceId"].as_str().unwrap_or("")),
                text(["来源位置", "來源位置", "ソースの場所", "Source location"]),
                printable(review.impact["sourceLocation"].as_str().unwrap_or("–")),
                text([
                    "当前目录资源数量",
                    "目前目錄資源數量",
                    "現在のカタログ項目数",
                    "Current catalog resources"
                ]),
                review.impact["currentResources"],
            )
        } else if review.kind.starts_with("playlist.") || review.kind == "history.revert" {
            format!(
                "{header}{}  {}\n{}  {} → {}\n{}  {} → {}\n\n{action}\n{route}\n\n{}\n{}\n\n{}\n{}",
                text(["片单标识", "片單識別碼", "プレイリスト ID", "Playlist ID"]),
                printable(review.impact["playlistId"].as_str().unwrap_or("–")),
                text(["片单名称", "片單名稱", "プレイリスト名", "Playlist name"]),
                printable(before["name"].as_str().unwrap_or("–")),
                printable(after["name"].as_str().unwrap_or("–")),
                text(["条目数", "項目數", "項目数", "Entries"]),
                before["itemCount"].as_u64().unwrap_or(0),
                after["itemCount"].as_u64().unwrap_or(0),
                text(["原条目顺序", "原項目順序", "現在の順序", "Original entries"]),
                playlist_entries(before),
                text([
                    "变更后条目顺序",
                    "變更後項目順序",
                    "変更後の順序",
                    "Proposed entries"
                ]),
                playlist_entries(after),
            )
        } else {
            let explanation = match operation {
                Operation::Manage { command } => {
                    use crate::mcp_contract::administration::Administration;
                    match command {
                        Administration::Desktop { .. } => text([
                            "Windows 同一会话只运行一个桌面实例。关闭或重启可能终止播放。",
                            "Windows 同一工作階段只執行一個桌面執行個體。關閉或重新啟動可能停止播放。",
                            "同一 Windows セッションでは 1 インスタンスのみです。終了または再起動で再生が停止する場合があります。",
                            "Only one desktop instance can run in the Windows session. Stop or restart may end playback.",
                        ]),
                        Administration::SetCredential { .. } => text([
                            "批准后在 CLI 本机掩码窗口录入。",
                            "授權後在 CLI 本機遮罩視窗輸入。",
                            "許可後、CLI のローカル入力欄に認証情報を入力します。",
                            "After approval, enter the credential in the masked local CLI window.",
                        ]),
                        Administration::PrepareRestore { .. } => text([
                            "只保存恢复计划。覆盖数据需要另行批准。",
                            "僅儲存還原計畫。覆寫資料需要另行授權。",
                            "復元計画のみを保存します。上書きには別の許可が必要です。",
                            "Saves the restore plan. Replacing data requires separate approval.",
                        ]),
                        Administration::Restore { .. } => text([
                            "覆盖影视目录和配置，并保留恢复前检查点。",
                            "覆寫影視目錄和設定，並保留還原前檢查點。",
                            "カタログと設定を上書きし、復元前のチェックポイントを残します。",
                            "Replaces the catalog and configuration and retains a pre-restore checkpoint.",
                        ]),
                        Administration::SetAccount { .. } => text([
                            "提交到已同步的服务器账号，随后回读实际状态。",
                            "提交至已同步的伺服器帳號，再讀回實際狀態。",
                            "同期済みのサーバーアカウントを更新し、状態を確認します。",
                            "Writes to the synced server account and reads the resulting state.",
                        ]),
                        _ => text([
                            "执行所列管理操作。",
                            "執行所列管理作業。",
                            "表示された管理操作を実行します。",
                            "Runs the administration operation shown below.",
                        ]),
                    }
                }
                Operation::SaveDomainPlan { .. } | Operation::PrepareRevert { .. } => text([
                    "仅保存计划。",
                    "僅儲存計畫。",
                    "計画のみを保存します。",
                    "Saves the plan only.",
                ]),
                Operation::ScrapeRoot { .. } | Operation::ResumeTask { .. }
                    if review.impact["limit"].is_number() =>
                {
                    text([
                        "按所列范围查询 TMDB，落盘候选可人工审核。",
                        "按所列範圍查詢 TMDB，落盤候選可人工審核。",
                        "指定範囲で TMDB を参照し、保存した候補を確認できます。",
                        "Queries TMDB within the shown scope. Published candidates can be reviewed.",
                    ])
                }
                Operation::CancelTask { .. } => text([
                    "已发布的批次会保留。",
                    "已發佈的批次會保留。",
                    "公開済みのバッチは保持します。",
                    "Published batches are retained.",
                ]),
                Operation::CreateManualWork { .. } => text([
                    "建立作品并应用所列绑定。没有自动撤销计划。",
                    "建立作品並套用所列繫結。沒有自動復原計畫。",
                    "作品と指定の紐付けを登録します。自動取り消しはありません。",
                    "Creates the work and applies the listed bindings. No automatic inverse plan is available.",
                ]),
                _ => text([
                    "支持的提交可通过历史预检反向计划。",
                    "支援的提交可透過歷程預覽復原計畫。",
                    "対応する変更は履歴から取り消しを確認できます。",
                    "For supported changes, change history can preview an inverse plan.",
                ]),
            };
            let impact =
                serde_json::to_string_pretty(&review.impact).map_err(|_| Failure::response())?;
            let impact = impact.lines().map(printable).collect::<Vec<_>>().join("\n");
            format!("{header}{explanation}\n{route}\n\n{impact}")
        };
        Ok(Self {
            title,
            body,
            approve,
            cancel,
        })
    }
}

fn playlist_entries(playlist: &Value) -> String {
    let mut lines = Vec::new();
    if let Some(items) = playlist["items"].as_array() {
        for (position, entry) in items.iter().enumerate() {
            let source = entry["sourceId"]
                .as_str()
                .or_else(|| playlist["sourceId"].as_str())
                .unwrap_or("–");
            let target = printable(entry["target"].as_str().unwrap_or("–"));
            let path = entry["pinnedPath"]
                .as_str()
                .map(printable)
                .unwrap_or_default();
            lines.push(format!(
                "{}. {} · {target} {path}",
                position + 1,
                printable(source)
            ));
        }
    }
    lines.join("\n")
}

fn printable(value: &str) -> String {
    value
        .chars()
        .map(|ch| {
            if ch.is_control() || matches!(ch, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}') {
                '�'
            } else {
                ch
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mcp_policy::{Autonomy, Risk};

    #[test]
    fn autonomy_uses_the_strictest_applicable_requirement() {
        for (level, expected) in [
            (Autonomy::Balanced, [false, false, true, true]),
            (Autonomy::ConfirmAllWrites, [false, true, true, true]),
            (Autonomy::High, [false, false, false, true]),
        ] {
            for (risk, confirm) in [
                Risk::ReadOnly,
                Risk::LowRiskWrite,
                Risk::BatchWrite,
                Risk::High,
            ]
            .into_iter()
            .zip(expected)
            {
                assert_eq!(
                    level.requires_confirmation(risk, Route::OnlineOnly),
                    confirm
                );
                assert_eq!(
                    level.requires_confirmation(risk, Route::OfflineExclusive),
                    risk != Risk::ReadOnly
                );
            }
        }
    }

    #[test]
    fn defaults_apply_only_to_missing_policy_and_accept_requires_explicit_true() {
        assert_eq!(Autonomy::read(&json!({})), Some(Autonomy::Balanced));
        assert_eq!(Autonomy::read(&json!({"mcp":{}})), Some(Autonomy::Balanced));
        for invalid in [
            json!({"mcp":null}),
            json!({"mcp":{"autonomyLevel":"future"}}),
            json!({"mcp":{"autonomyLevel":null}}),
        ] {
            assert_eq!(Autonomy::read(&invalid), None);
        }
        assert!(
            decision(
                ElicitResult::new(ElicitationAction::Accept).with_content(json!({"approve":true}))
            )
            .is_ok()
        );
        assert!(decision(ElicitResult::new(ElicitationAction::Accept)).is_err());
        assert!(
            decision(
                ElicitResult::new(ElicitationAction::Accept)
                    .with_content(json!({"approve":"true"}))
            )
            .is_err()
        );
        assert!(decision(ElicitResult::new(ElicitationAction::Decline)).is_err());
        assert!(decision(ElicitResult::new(ElicitationAction::Cancel)).is_err());
    }
}
