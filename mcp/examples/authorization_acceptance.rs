use std::{env, path::PathBuf};

use rmcp::{
    RoleServer, ServerHandler, ServiceExt,
    handler::server::{
        tool::{InputResponses, RequestState},
        wrapper::Parameters,
    },
    model::{CallToolResponse, ServerCapabilities, ServerConfig},
    schemars::{self, JsonSchema},
    service::RequestContext,
    tool, tool_handler, tool_router,
};
use serde::Deserialize;
use serde_json::Value;
use streampath_mcp::{approval::ApprovalBroker, cli::Failure, mcp_contract::Proposal};

struct Acceptance {
    spc: PathBuf,
    broker: ApprovalBroker,
}

#[derive(Deserialize, JsonSchema)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct TestInput {
    data_dir: PathBuf,
    proposal: Value,
}

#[tool_router]
impl Acceptance {
    #[tool(
        description = "Exercise guarded playlist authorization using isolated acceptance fixtures."
    )]
    async fn exercise_authorization(
        &self,
        Parameters(input): Parameters<TestInput>,
        RequestState(state): RequestState,
        InputResponses(responses): InputResponses,
        context: RequestContext<RoleServer>,
    ) -> CallToolResponse {
        let Ok(proposal) = serde_json::from_value::<Proposal>(input.proposal) else {
            return Failure::invalid("The acceptance proposal is invalid.")
                .tool_result()
                .into();
        };
        self.broker
            .submit(
                &self.spc,
                &input.data_dir,
                proposal,
                state,
                responses,
                context,
            )
            .await
    }
}

#[tool_handler]
impl ServerHandler for Acceptance {
    fn get_info(&self) -> ServerConfig {
        ServerConfig::new(ServerCapabilities::builder().enable_tools().build())
    }
}

#[tokio::main(flavor = "current_thread")]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let spc = env::current_exe()?.with_file_name("spc.exe");
    Acceptance {
        spc,
        broker: ApprovalBroker::default(),
    }
    .serve(rmcp::transport::stdio())
    .await?
    .waiting()
    .await?;
    Ok(())
}
