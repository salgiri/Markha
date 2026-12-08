//! Whether a newer Markha is out.
//!
//! Markha can't update itself (that needs a paid Apple developer account), so
//! it asks GitHub for its latest release and, when that is newer, says so and
//! links to the download. The app fetches [`LATEST_RELEASE_API`] with its own
//! HTTP stack; this module reads the answer, so every platform decides alike.

use serde::Deserialize;

/// GitHub's latest published release (drafts and pre-releases excluded).
pub const LATEST_RELEASE_API: &str = "https://api.github.com/repos/salgiri/Markha/releases/latest";

/// Every release page starts with this. A link anywhere else is never opened.
const RELEASES_PAGE: &str = "https://github.com/salgiri/Markha/releases/";

#[derive(Clone, Debug, PartialEq)]
pub struct NewVersion {
    /// As people read it: `2.1.0`.
    pub version: String,
    /// The release's page on GitHub, with its notes and the download.
    pub page: String,
}

#[derive(Deserialize)]
struct Release {
    tag_name: String,
    #[serde(default)]
    html_url: String,
    #[serde(default)]
    draft: bool,
    #[serde(default)]
    prerelease: bool,
}

/// Read GitHub's answer for the latest release. `Ok(Some)` when it is newer
/// than `current`, `Ok(None)` when Markha is up to date, `Err` when the answer
/// or a version can't be read.
pub fn newer_version(github_json: &str, current: &str) -> Result<Option<NewVersion>, String> {
    let release: Release =
        serde_json::from_str(github_json).map_err(|e| format!("unexpected answer: {e}"))?;
    if release.draft || release.prerelease {
        return Ok(None);
    }
    let latest =
        parse(&release.tag_name).ok_or_else(|| format!("unreadable version {:?}", release.tag_name))?;
    let mine = parse(current).ok_or_else(|| format!("this build's version {current:?} is unreadable"))?;
    if latest <= mine {
        return Ok(None);
    }
    let page = if release.html_url.starts_with(RELEASES_PAGE) {
        release.html_url
    } else {
        format!("{RELEASES_PAGE}latest")
    };
    Ok(Some(NewVersion { version: format!("{}.{}.{}", latest.0, latest.1, latest.2), page }))
}

/// `v2.1.0`, `2.1.0` or `2.1` → `(2, 1, 0)`. Anything after a `-` or `+`
/// (a pre-release or build tag) is not part of the comparison.
fn parse(text: &str) -> Option<(u64, u64, u64)> {
    let core = text.trim().trim_start_matches('v').split(['-', '+']).next()?;
    let mut parts = core.split('.').map(|p| p.parse::<u64>());
    let major = parts.next()?.ok()?;
    let minor = parts.next().unwrap_or(Ok(0)).ok()?;
    let patch = parts.next().unwrap_or(Ok(0)).ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some((major, minor, patch))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn answer(tag: &str, url: &str) -> String {
        format!(
            r#"{{"tag_name": "{tag}", "html_url": "{url}", "draft": false, "prerelease": false, "assets": []}}"#
        )
    }

    const PAGE: &str = "https://github.com/salgiri/Markha/releases/tag/v2.1.0";

    #[test]
    fn a_newer_release_is_offered_with_its_page() {
        assert_eq!(
            newer_version(&answer("v2.1.0", PAGE), "2.0.0"),
            Ok(Some(NewVersion { version: "2.1.0".into(), page: PAGE.into() }))
        );
        assert_eq!(newer_version(&answer("v10.0.0", PAGE), "9.9.9").map(|n| n.is_some()), Ok(true));
    }

    #[test]
    fn the_same_or_an_older_release_is_not() {
        assert_eq!(newer_version(&answer("v2.0.0", PAGE), "2.0.0"), Ok(None));
        assert_eq!(newer_version(&answer("v1.9.9", PAGE), "2.0.0"), Ok(None));
        assert_eq!(newer_version(&answer("2.0", PAGE), "2.0.0"), Ok(None));
    }

    #[test]
    fn drafts_and_prereleases_are_ignored() {
        let json = r#"{"tag_name": "v3.0.0", "html_url": "", "prerelease": true}"#;
        assert_eq!(newer_version(json, "2.0.0"), Ok(None));
    }

    #[test]
    fn a_link_outside_markhas_releases_is_replaced() {
        let offered = newer_version(&answer("v2.1.0", "https://example.com/markha.dmg"), "2.0.0");
        assert_eq!(offered.map(|n| n.map(|n| n.page)), Ok(Some(format!("{RELEASES_PAGE}latest"))));
    }

    #[test]
    fn unreadable_answers_and_versions_are_errors() {
        assert!(newer_version("<html>rate limited</html>", "2.0.0").is_err());
        assert!(newer_version(&answer("latest", PAGE), "2.0.0").is_err());
        assert!(newer_version(&answer("v2.1.0", PAGE), "development build").is_err());
        assert_eq!(parse("v2.1.0-beta.1"), Some((2, 1, 0)));
        assert_eq!(parse("2.1.0.4"), None);
    }
}
