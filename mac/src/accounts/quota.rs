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

pub(super) async fn read(app: &App, vault: &mut Vault, home: &Path, id: &str) -> Api<Value> {
    let pending = vault.entry(id)?.pending;
    let session = Session::open(&app.root, home, id, vault.credential(id)?, pending)?;
    let workspace = profile(session.auth())?.workspace;
    let bin = config::account_binary(&app.root)?;
    // Serialize credential rotation with switches and wakes, but bound the
    // wait for one account even if the service is offline.
    let result = timeout(Duration::from_secs(12), async {
        let mut client = rpc::Client::isolated(&bin, session.dir.path()).await?;
        let reply = client
            .request(
                "account/rateLimits/read",
                json!({"excludeResetCreditDetails":true}),
            )
            .await?;
        windows(&reply, &workspace)
    })
    .await;
    session.finish(vault, home, id)?;
    result.map_err(|_| err(504, "额度查询超时"))?
}
