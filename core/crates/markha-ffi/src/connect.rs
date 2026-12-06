//! Connecting accounts from the app: the provider list, password and browser
//! sign-in, and a new password for a saved connection.
//!
//! The flow: `connect_*` returns the new connection's name, then `add_cloud`
//! makes a cloud of it. If the person backs out between the two, the app calls
//! `discard_connection`.

use std::sync::{Arc, Mutex};

use markha_core::connect::{self, ConnectError, Provider, SignIn};
use markha_core::runner::Command;
use markha_core::status::SyncStatus;
use tokio_util::sync::CancellationToken;

use crate::{MarkhaEngine, MarkhaError};

#[derive(Debug, Clone, PartialEq, uniffi::Enum)]
pub enum SignInMethod {
    /// The provider's page in the browser.
    Browser,
    /// A login and a password typed into the app.
    Password { user_label: String, password_label: String, hint: String, help_url: String },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ProviderInfo {
    /// Stable; stored with the cloud.
    pub id: String,
    pub name: String,
    pub sign_in: SignInMethod,
}

impl From<&Provider> for ProviderInfo {
    fn from(p: &Provider) -> ProviderInfo {
        ProviderInfo {
            id: p.id.into(),
            name: p.name.into(),
            sign_in: match p.sign_in {
                SignIn::Browser => SignInMethod::Browser,
                SignIn::Password { user_label, password_label, hint, help_url } => SignInMethod::Password {
                    user_label: user_label.into(),
                    password_label: password_label.into(),
                    hint: hint.into(),
                    help_url: help_url.into(),
                },
            },
        }
    }
}

/// The clouds Markha can connect.
#[uniffi::export]
pub fn providers() -> Vec<ProviderInfo> {
    connect::PROVIDERS.iter().map(ProviderInfo::from).collect()
}

/// Implemented by the app during a browser sign-in.
#[uniffi::export(with_foreign)]
pub trait SignInObserver: Send + Sync {
    /// The sign-in page's address, for a "didn't open?" button. rclone opens
    /// the browser by itself.
    fn sign_in_link(&self, url: String);
}

#[uniffi::export]
impl MarkhaEngine {
    /// Check a login and password with the provider and save the connection.
    /// Returns its name for `add_cloud`; nothing is saved when refused.
    pub async fn connect_with_password(
        &self,
        provider_id: String,
        display_name: String,
        user: String,
        password: String,
    ) -> Result<String, MarkhaError> {
        let provider = find(&provider_id)?;
        let engine = self.engine().ok_or(MarkhaError::Stopped)?;
        self.on_runtime(async move {
            let env = engine.env();
            let remote = new_name(env, provider, &display_name).await?;
            connect::connect_with_password(
                env,
                provider.backend,
                provider.options,
                &remote,
                &user,
                &password,
            )
            .await?;
            Ok(remote)
        })
        .await?
    }

    /// Sign in on the provider's page and save the connection. Returns its
    /// name for `add_cloud`. One at a time: rclone listens on a fixed port.
    pub async fn connect_in_browser(
        &self,
        provider_id: String,
        display_name: String,
        observer: Arc<dyn SignInObserver>,
    ) -> Result<String, MarkhaError> {
        let provider = find(&provider_id)?;
        let engine = self.engine().ok_or(MarkhaError::Stopped)?;
        let slot = SignInSlot::claim(&self.sign_in)?;
        let cancel = slot.token.clone();
        let result = self
            .on_runtime(async move {
                let env = engine.env();
                let remote = new_name(env, provider, &display_name).await?;
                let on_link = move |url: String| observer.sign_in_link(url);
                connect::connect_in_browser(
                    env,
                    provider.backend,
                    provider.options,
                    &remote,
                    on_link,
                    cancel,
                )
                .await?;
                Ok(remote)
            })
            .await;
        drop(slot);
        result?
    }

    /// Stop the browser sign-in in progress; its call returns `Cancelled`.
    pub fn cancel_sign_in(&self) {
        if let Some(token) = self.sign_in.lock().unwrap_or_else(|p| p.into_inner()).as_ref() {
            token.cancel();
        }
    }

    /// Give a cloud's connection a new password, once the provider accepts it.
    /// A cloud stopped by the old one syncs again straight away.
    pub async fn change_password(&self, cloud_id: String, password: String) -> Result<(), MarkhaError> {
        let engine = self.engine().ok_or(MarkhaError::Stopped)?;
        let snapshot = engine
            .clouds()
            .into_iter()
            .find(|s| s.profile.id == cloud_id)
            .ok_or_else(|| MarkhaError::UnknownCloud { id: cloud_id.clone() })?;
        self.on_runtime(async move {
            connect::change_password(engine.env(), &snapshot.profile.remote_name, &password).await?;
            if matches!(snapshot.status, SyncStatus::Error(_)) {
                engine.send(&cloud_id, Command::SyncNow { resync: false })?;
            }
            Ok(())
        })
        .await?
    }

    /// Delete a connection the person made and then backed out of. Refuses
    /// one a cloud syncs through. Files are not touched.
    pub async fn discard_connection(&self, remote_name: String) -> Result<(), MarkhaError> {
        let engine = self.engine().ok_or(MarkhaError::Stopped)?;
        if engine.uses_remote(&remote_name) {
            return Err(MarkhaError::InvalidCloud {
                reason: format!("a cloud still syncs through {remote_name}"),
            });
        }
        self.on_runtime(async move { Ok(connect::delete_remote(engine.env(), &remote_name).await?) }).await?
    }
}

fn find(id: &str) -> Result<&'static Provider, MarkhaError> {
    connect::provider(id)
        .ok_or_else(|| MarkhaError::InvalidCloud { reason: format!("unknown provider {id}") })
}

async fn new_name(
    env: &markha_core::Env,
    provider: &Provider,
    display: &str,
) -> Result<String, ConnectError> {
    let taken = connect::remote_names(env).await?;
    Ok(connect::unique_name(&connect::base_name(display, provider.id), &taken))
}

/// The one browser sign-in allowed at a time. Dropping it (the call finished,
/// or the app abandoned it) cancels the sign-in and frees the slot.
struct SignInSlot<'a> {
    slot: &'a Mutex<Option<CancellationToken>>,
    token: CancellationToken,
}

impl<'a> SignInSlot<'a> {
    fn claim(slot: &'a Mutex<Option<CancellationToken>>) -> Result<SignInSlot<'a>, MarkhaError> {
        let mut held = slot.lock().unwrap_or_else(|p| p.into_inner());
        if held.is_some() {
            return Err(MarkhaError::SignInBusy);
        }
        let token = CancellationToken::new();
        *held = Some(token.clone());
        Ok(SignInSlot { slot, token })
    }
}

impl Drop for SignInSlot<'_> {
    fn drop(&mut self) {
        self.token.cancel();
        *self.slot.lock().unwrap_or_else(|p| p.into_inner()) = None;
    }
}

impl From<ConnectError> for MarkhaError {
    fn from(e: ConnectError) -> Self {
        match e {
            ConnectError::Rejected(reason) => MarkhaError::SignInRejected { reason },
            ConnectError::Unreachable(reason) => MarkhaError::Offline { reason },
            ConnectError::Busy => MarkhaError::SignInBusy,
            ConnectError::Cancelled => MarkhaError::Cancelled,
            ConnectError::TimedOut => MarkhaError::TimedOut,
            ConnectError::UnknownRemote(name) => {
                MarkhaError::InvalidCloud { reason: format!("no connection named {name}") }
            }
            ConnectError::NameTaken(name) => {
                MarkhaError::InvalidCloud { reason: format!("a connection named {name} already exists") }
            }
            ConnectError::Rclone(reason) => MarkhaError::Io { reason },
        }
    }
}
