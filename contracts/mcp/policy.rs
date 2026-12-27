use serde::{Deserialize, Serialize};
use serde_json::Value;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Autonomy {
    Balanced,
    ConfirmAllWrites,
    High,
}

impl Autonomy {
    pub fn read(config: &Value) -> Option<Self> {
        match config.get("mcp") {
            None => Some(Self::Balanced),
            Some(Value::Object(group)) => match group.get("autonomyLevel") {
                None => Some(Self::Balanced),
                Some(value) => serde_json::from_value(value.clone()).ok(),
            },
            Some(_) => None,
        }
    }

    pub fn requires_confirmation(self, risk: Risk, route: Route) -> bool {
        match (risk, route, self) {
            (Risk::ReadOnly, _, _) => false,
            (_, Route::OfflineExclusive, _) | (Risk::High, _, _) => true,
            (_, _, Self::ConfirmAllWrites) | (Risk::BatchWrite, _, Self::Balanced) => true,
            _ => false,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Risk {
    ReadOnly,
    LowRiskWrite,
    BatchWrite,
    High,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Route {
    OnlineOnly,
    OfflineExclusive,
    FileOnly,
    TaskSignal,
    Direct,
}
