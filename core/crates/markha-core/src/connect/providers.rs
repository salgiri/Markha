//! The clouds Markha offers when connecting an account.
//!
//! Ids are stored in `config.json` (`provider`) and never change; v1 used the
//! same ones.

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum SignIn {
    /// The provider's own sign-in page in the browser, run by rclone.
    Browser,
    /// A login and a password typed into Markha.
    Password {
        user_label: &'static str,
        password_label: &'static str,
        /// What the person has to do first, in their words.
        hint: &'static str,
        help_url: &'static str,
    },
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Provider {
    pub id: &'static str,
    pub name: &'static str,
    /// rclone's backend.
    pub backend: &'static str,
    pub sign_in: SignIn,
    /// Fixed options for the new connection.
    pub options: &'static [(&'static str, &'static str)],
}

pub const PROVIDERS: &[Provider] = &[
    Provider {
        id: "gdrive",
        name: "Google Drive",
        backend: "drive",
        sign_in: SignIn::Browser,
        options: &[("scope", "drive")],
    },
    Provider {
        id: "mailru",
        name: "Mail.ru Cloud",
        backend: "mailru",
        sign_in: SignIn::Password {
            user_label: "Email",
            password_label: "App password",
            // Narrower scopes fail with "invalid username or password".
            hint: "Mail.ru needs an app password, not your usual one. Create it under Security → App \
                   passwords and choose full access (all protocols).",
            help_url: "https://account.mail.ru/user/2-step-auth/passwords",
        },
        options: &[],
    },
    // Yandex Disk is left out until it passes a real two-way sync: rclone's own bisync tests
    // currently fail on it almost entirely (rclone.org/bisync, "Supported backends", 2026-11).
    // Clouds set up with it earlier keep syncing; only adding new ones is off.
    Provider { id: "dropbox", name: "Dropbox", backend: "dropbox", sign_in: SignIn::Browser, options: &[] },
    // rclone picks the account's own drive after sign-in.
    Provider {
        id: "onedrive",
        name: "OneDrive",
        backend: "onedrive",
        sign_in: SignIn::Browser,
        options: &[],
    },
    Provider {
        id: "box",
        name: "Box",
        backend: "box",
        sign_in: SignIn::Browser,
        options: &[("box_sub_type", "user")],
    },
];

pub fn provider(id: &str) -> Option<&'static Provider> {
    PROVIDERS.iter().find(|p| p.id == id)
}
