//! What the person chose: the folders DigUp searches, what it skips in them, the hotkey, and whether setup is done. A
//! JSON file in the app's config folder (%APPDATA%\com.abdurrahim.DigUp on Windows, ~/.config/com.abdurrahim.DigUp on
//! Linux). Launch arguments (`--roots`, `--hotkey`) stand in for it in dev runs.

use crate::hours::Hours;
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    /// The folders searched and kept indexed.
    pub folders: Vec<String>,
    /// Folders inside them that aren't (`FolderSelection` in the engine).
    pub skipped: Vec<String>,
    /// The folders whose index shows up in search results, as a subset of `folders` (the index set). Empty: same as
    /// `folders` (indexed ⇒ searched). "Pausing" a folder keeps its index but removes it from here; it's searched again
    /// by adding it back — the index is never rebuilt, unlike `folders`.
    pub search_roots: Vec<String>,
    /// Folders inside the searched ones that aren't searched (`FolderSelection` on top of `search_roots`).
    pub search_skipped: Vec<String>,
    /// File extensions left out ("heic", "txt").
    pub skip_types: Vec<String>,
    /// The panel's hotkey (Tauri's accelerator form); empty: the default.
    pub hotkey: String,
    /// Onboarding is done: the shell starts in the tray.
    pub set_up: bool,
    /// The panel sits centered where the desktop places windows itself (Wayland), in a window that fills the screen.
    pub center_panel: bool,
    /// Index only between these times of day (hours.rs); the times are kept while it's off.
    pub index_hours_on: bool,
    pub index_hours: Hours,
    /// Code search: its folders (an index of its own, code.sqlite), the folders skipped inside them, and the editor its
    /// results open in (editors.rs: an editor's id, "" for the first one found, "default" for the file's default app).
    pub code_folders: Vec<String>,
    pub code_skipped: Vec<String>,
    pub code_editor: String,
    /// Code search was turned off and its index is still to be deleted (Windows won't delete a file a helper has open).
    pub delete_code_index: bool,
    /// Where the window was left, for the next time it opens.
    pub window: Option<WindowPlace>,
    /// A click on the tray icon (Windows): "panel" shows the search panel, anything else opens the window.
    pub tray_click: String,
    /// The daily check for updates was turned off (Settings → General; it's on by default).
    pub update_checks_off: bool,
    /// The model runs on the processor even where the graphics card measured faster (Settings → General): for a card
    /// whose results come back wrong or empty. The helpers get `DIGUP_DEVICE=cpu`.
    pub processor_only: bool,
    /// Where the model files are fetched from on first download: `huggingface` (huggingface.co, the default) or
    /// `hf-mirror` (hf-mirror.com, the community mirror for places huggingface.co is unreachable).
    pub model_source: String,
    /// When DigUp last checked for updates (seconds since 1970).
    pub update_checked: u64,
    /// Named search profiles ("Work", "Games", …), each a set of folders to search. Switching a profile changes only the
    /// *search* set — it never rebuilds the index. `active_profile` names the one in effect (None: the built-in "all").
    #[serde(default)]
    pub profiles: Vec<Profile>,
    /// The active profile's name, or `None` for the built-in "all" (= search everything indexed).
    pub active_profile: Option<String>,
}

/// A named search profile: the folders whose index shows up in search while it's active. These are a *search* set only —
/// what's indexed is still decided by `folders`/`skipped`, shared across all profiles (so a file is embedded once, then
/// shown or hidden per profile without re-indexing).
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Profile {
    pub name: String,
    pub folders: Vec<String>,
}

/// The window's size inside its frame (logical pixels), where it was (physical; Wayland doesn't tell), and whether it
/// filled the screen.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct WindowPlace {
    pub width: f64,
    pub height: f64,
    pub x: Option<i32>,
    pub y: Option<i32>,
    pub maximized: bool,
}

impl Settings {
    /// The file's settings, or the defaults when there's none (or it can't be read).
    pub fn load(path: &Path) -> Settings {
        std::fs::read(path).ok().and_then(|data| serde_json::from_slice(&data).ok()).unwrap_or_default()
    }

    /// The folders whose index shows up in search: `search_roots` when set, else `folders` (indexed ⇒ searched, the
    /// pre-tree behaviour and the default for a fresh index). Narrowed to the indexed set either way, so a folder whose
    /// index is dropped (its files leave the index) also leaves the search results — even if a stale `search_roots`
    /// entry still lists it.
    pub fn effective_search_roots(&self) -> Vec<String> {
        if self.search_roots.is_empty() {
            return self.folders.clone();
        }
        // Only search roots that are still under an indexed folder count; a dropped index is unsearchable.
        self.search_roots.iter().filter(|root| {
            self.folders.iter().any(|indexed| root.as_str() == indexed.as_str() || root.starts_with(indexed.as_str()))
        }).cloned().collect()
    }

    /// The folders searched right now: the active profile's set when one is active, otherwise the usual "all" (the
    /// indexed ⇒ searched default). Always narrowed to the indexed set, so a profile listing a folder whose index was
    /// dropped simply doesn't search it.
    pub fn active_search_folders(&self) -> Vec<String> {
        let wanted = match &self.active_profile {
            Some(name) => self.profiles.iter().find(|p| &p.name == name).map(|p| p.folders.clone()).unwrap_or_default(),
            None => return self.effective_search_roots(),
        };
        if wanted.is_empty() {
            return Vec::new();   // an explicit empty profile searches nothing
        }
        wanted.into_iter().filter(|root| {
            self.folders.iter().any(|indexed| root.as_str() == indexed.as_str() || root.starts_with(indexed.as_str()))
        }).collect()
    }

    /// The model download source as the helper reads it: `hf-mirror` when chosen, otherwise the built-in `huggingface`
    /// (the default for a fresh or older settings file that never stored one).
    pub fn model_source(&self) -> String {
        if self.model_source == "hf-mirror" { "hf-mirror".into() } else { "huggingface".into() }
    }

    /// Written whole to a temporary file first, so a crash never leaves half of it.
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        if let Some(folder) = path.parent() {
            std::fs::create_dir_all(folder)?;
        }
        let temporary = path.with_extension("json.new");
        std::fs::write(&temporary, serde_json::to_vec_pretty(self)?)?;
        std::fs::rename(temporary, path)
    }
}
