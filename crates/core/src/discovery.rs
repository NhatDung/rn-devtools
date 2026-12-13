use crate::{Result, Target};

/// Lists debuggable Hermes targets from a Metro dev server (e.g. http://localhost:8081).
pub async fn list_targets(metro_url: &str) -> Result<Vec<Target>> {
    let url = format!("{}/json/list", metro_url.trim_end_matches('/'));
    Ok(reqwest::get(url).await?.json().await?)
}

fn page_of(t: &Target) -> u64 {
    t.id.rsplit('-').next().and_then(|p| p.parse().ok()).unwrap_or(0)
}

/// Finds the current incarnation of `previous` after an app reload. Metro keeps the same
/// device/app/title but issues a new page id, so match on those and take the newest page.
pub fn find_successor<'a>(targets: &'a [Target], previous: &Target) -> Option<&'a Target> {
    targets
        .iter()
        .filter(|t| {
            t.title == previous.title
                && t.description == previous.description
                && t.device_name == previous.device_name
        })
        .max_by_key(|t| page_of(t))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(id: &str, title: &str) -> Target {
        Target {
            id: id.into(),
            title: title.into(),
            description: "app".into(),
            ws_url: format!("ws://h/{id}"),
            device_name: "sim".into(),
        }
    }

    #[test]
    fn picks_newest_page_of_same_runtime() {
        let all = vec![t("d-1", "Bridge"), t("d-3", "Bridge"), t("d-2", "Reanimated"), t("d-10", "Bridge")];
        assert_eq!(find_successor(&all, &all[0]).unwrap().id, "d-10");
    }
}
