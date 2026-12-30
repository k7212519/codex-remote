use super::*;

// Only return the two Codex windows. The full reply can contain account,
// billing and provider metadata. Durations, not slot positions, identify them.
pub(super) fn windows(reply: &Value, workspace: &str) -> Api<Value> {
    if reply["accountId"]
        .as_str()
        .is_some_and(|id| id != workspace)
    {
        return Err(err(409, "额度所属账号不匹配"));
    }
    let bucket = reply["rateLimitsByLimitId"]
        .get("codex")
        .unwrap_or(&reply["rateLimits"]);
    let mut result = json!({});
    for window in [&bucket["primary"], &bucket["secondary"]] {
        let key = match window["windowDurationMins"].as_u64() {
            Some(300) => "fiveHour",
            Some(10080) => "weekly",
            _ => continue,
        };
        if let Some(used) = window["usedPercent"].as_f64() {
            result[key] = json!({
                "remainingPercent": (100. - used).clamp(0., 100.),
                "resetsAt": window["resetsAt"].as_i64().filter(|v| *v > 0)
            });
        }
    }
    Ok(result)
}

pub(super) struct Snapshot {
    pub windows: Value,
    pub allowed: Option<bool>,
}

pub(super) async fn query(bin: &Path, session: &Session) -> Api<Snapshot> {
    let workspace = profile(session.auth())?.workspace;
    timeout(Duration::from_secs(12), async {
        let mut client = rpc::Client::isolated(bin, session.dir.path()).await?;
        let reply = client
            .request(
                "account/rateLimits/read",
                json!({"excludeResetCreditDetails":true}),
            )
            .await?;
        Ok(Snapshot {
            windows: windows(&reply, &workspace)?,
            // The desktop protocol explicitly forbids inferring recovery from
            // a reset timestamp or remaining percentages.
            allowed: reply["ordinaryUsageAllowed"].as_bool(),
        })
    })
    .await
    .map_err(|_| err(504, "额度查询超时"))?
}

// The caller holds the account lock throughout the batch. Only isolated
// app-server reads overlap. Commit rotated credentials to one vault in order.
pub(super) async fn read(
    app: &App,
    vault: &mut Vault,
    home: &Path,
    ids: Vec<String>,
    single: bool,
) -> Api<Value> {
    use futures_util::{StreamExt, stream::FuturesUnordered};
    if ids.len() > 6 {
        return Err(err(400, "每次最多查询 6 个账号"));
    }
    let bin = config::account_binary(&app.root)?;
    let mut pending = FuturesUnordered::new();
    let mut results = json!({});
    for id in ids {
        let session = vault
            .credential(&id)
            .and_then(|auth| Session::open(&app.root, home, &id, auth, vault.entries[&id].pending));
        let bin = &bin;
        pending.push(async move {
            let result = match session {
                Ok(session) => {
                    let reply = query(bin, &session).await;
                    Ok((session, reply))
                }
                Err(error) => Err(error),
            };
            (id, result)
        });
    }
    while let Some((id, result)) = pending.next().await {
        let reply = result.and_then(|(session, reply)| {
            session.finish(vault, home, &id)?;
            reply.map(|snapshot| snapshot.windows)
        });
        if single {
            return reply;
        }
        results[id] = reply.unwrap_or_else(|error| json!({"error":error.1}));
    }
    Ok(results)
}
