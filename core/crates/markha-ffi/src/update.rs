//! Whether a newer Markha is out. The app fetches [`latest_release_api`] with
//! its own HTTP stack; the core reads the answer, so every platform decides alike.

use markha_core::update;

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum UpdateAnswer {
    UpToDate,
    /// `page` is the release's page on GitHub, with its notes and the download.
    Newer {
        version: String,
        page: String,
    },
    Unreadable {
        reason: String,
    },
}

/// GitHub's latest release of Markha, as JSON.
#[uniffi::export]
pub fn latest_release_api() -> String {
    update::LATEST_RELEASE_API.into()
}

/// Read GitHub's answer against the running version (`2.0.0`).
#[uniffi::export]
pub fn read_update_answer(github_json: String, current_version: String) -> UpdateAnswer {
    match update::newer_version(&github_json, &current_version) {
        Ok(Some(new)) => UpdateAnswer::Newer { version: new.version, page: new.page },
        Ok(None) => UpdateAnswer::UpToDate,
        Err(reason) => UpdateAnswer::Unreadable { reason },
    }
}
