//! Workspace path confinement shared by all built-in file tools.
//!
//! Every path is resolved to a canonical absolute path before any I/O. For
//! paths that do not exist yet we canonicalize the nearest existing ancestor
//! and append the remaining (lexically normalised) components. That catches
//! both `..` traversal and symlink escapes, and keeps Windows `\\?\` prefixes
//! consistent between the workspace, the data directory and candidate paths.

use std::ffi::OsString;
use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf};

use crate::ToolError;

#[derive(Clone, Debug)]
pub(crate) struct PathPolicy {
    workspace: PathBuf,
    data_dir: PathBuf,
}

impl PathPolicy {
    pub(crate) fn new(workspace: &Path, data_dir: &Path) -> Result<Self, ToolError> {
        let workspace_canon = fs::canonicalize(workspace).map_err(|e| {
            ToolError::Other(format!(
                "workspace {} is not accessible: {e}",
                workspace.display()
            ))
        })?;
        if !workspace_canon.is_dir() {
            return Err(ToolError::Other(format!(
                "workspace {} is not a directory",
                workspace.display()
            )));
        }
        let raw_data = if data_dir.is_absolute() {
            data_dir.to_path_buf()
        } else {
            workspace_canon.join(data_dir)
        };
        let data_dir_canon = canonicalize_allow_missing(&raw_data).map_err(|e| {
            ToolError::Other(format!(
                "cannot resolve harness data directory {}: {e}",
                raw_data.display()
            ))
        })?;
        Ok(Self {
            workspace: workspace_canon,
            data_dir: data_dir_canon,
        })
    }

    pub(crate) fn workspace(&self) -> &Path {
        &self.workspace
    }

    /// True when `canon` is inside (or equal to) the harness data directory.
    /// On Windows the comparison is ASCII/Unicode case-insensitive: a
    /// not-yet-existing `.KIMI` must not bypass a configured `.kimi` block.
    pub(crate) fn in_data_dir(&self, canon: &Path) -> bool {
        path_is_within(canon, &self.data_dir)
    }

    /// Lexically normalise a workspace-relative or absolute path. The result
    /// is not trusted until it has been canonicalized and checked.
    fn candidate(&self, raw: &str) -> Result<PathBuf, ToolError> {
        if raw.is_empty() {
            return Err(ToolError::InvalidArgs("path must not be empty".to_string()));
        }
        let given = Path::new(raw);
        let joined = if given.is_absolute() {
            given.to_path_buf()
        } else {
            self.workspace.join(given)
        };
        normalize_absolute(&joined).ok_or_else(|| ToolError::PathEscapes(raw.to_string()))
    }

    /// Resolve an existing path for reading. The target must exist and its
    /// fully resolved location must be inside the workspace.
    pub(crate) fn resolve_read(&self, raw: &str) -> Result<PathBuf, ToolError> {
        let candidate = self.candidate(raw)?;
        match fs::canonicalize(&candidate) {
            Ok(canon) => {
                if canon.starts_with(&self.workspace) {
                    Ok(canon)
                } else {
                    Err(ToolError::PathEscapes(raw.to_string()))
                }
            }
            Err(err) => {
                // A missing path that is clearly outside the workspace should
                // still produce the specific "escapes workspace" message.
                if let Ok(normalized) = canonicalize_allow_missing(&candidate) {
                    if !normalized.starts_with(&self.workspace) {
                        return Err(ToolError::PathEscapes(raw.to_string()));
                    }
                }
                Err(ToolError::Other(format!("cannot access {raw}: {err}")))
            }
        }
    }

    /// Resolve a path for writing/editing. Existing components are fully
    /// canonicalized (following symlinks); missing trailing components are
    /// appended to the canonical nearest existing ancestor. The result must be
    /// inside the workspace and must not be inside the data directory.
    pub(crate) fn resolve_write(&self, raw: &str) -> Result<PathBuf, ToolError> {
        let candidate = self.candidate(raw)?;
        let canon = canonicalize_allow_missing(&candidate)
            .map_err(|e| ToolError::Other(format!("cannot resolve write path {raw}: {e}")))?;
        if !canon.starts_with(&self.workspace) {
            return Err(ToolError::PathEscapes(raw.to_string()));
        }
        if self.in_data_dir(&canon) {
            return Err(ToolError::Other(format!(
                "cannot modify {raw}: path is inside the harness data directory ({})",
                self.data_dir.display()
            )));
        }
        Ok(canon)
    }

    /// Workspace-relative display path with forward slashes.
    pub(crate) fn relative_display(&self, canon: &Path) -> String {
        match canon.strip_prefix(&self.workspace) {
            Ok(rel) if rel.as_os_str().is_empty() => ".".to_string(),
            Ok(rel) => rel
                .components()
                .filter_map(|c| match c {
                    Component::Normal(s) => Some(s.to_string_lossy().into_owned()),
                    _ => None,
                })
                .collect::<Vec<_>>()
                .join("/"),
            Err(_) => canon.display().to_string(),
        }
    }
}

/// Prefix test used for the harness data directory. Windows paths are
/// case-insensitive even when the trailing directory does not exist yet.
fn path_is_within(candidate: &Path, base: &Path) -> bool {
    #[cfg(windows)]
    {
        let c: Vec<String> = candidate
            .components()
            .map(|part| part.as_os_str().to_string_lossy().to_lowercase())
            .collect();
        let b: Vec<String> = base
            .components()
            .map(|part| part.as_os_str().to_string_lossy().to_lowercase())
            .collect();
        !b.is_empty() && c.len() >= b.len() && c[..b.len()] == b[..]
    }
    #[cfg(not(windows))]
    {
        candidate.starts_with(base)
    }
}

/// Pure lexical normalisation of an absolute path: resolves `.` and `..`
/// without touching the filesystem. Returns `None` when `..` would climb above
/// the filesystem root (or above the start of a relative path).
fn normalize_absolute(path: &Path) -> Option<PathBuf> {
    let mut out = PathBuf::new();
    let mut normal_count: usize = 0;
    for comp in path.components() {
        match comp {
            Component::Prefix(_) => {
                out.push(comp.as_os_str());
                normal_count = 0;
            }
            Component::RootDir => {
                out.push(comp.as_os_str());
                normal_count = 0;
            }
            Component::CurDir => {}
            Component::ParentDir => {
                if normal_count == 0 {
                    return None;
                }
                out.pop();
                normal_count -= 1;
            }
            Component::Normal(part) => {
                out.push(part);
                normal_count += 1;
            }
        }
    }
    Some(out)
}

/// Canonicalize `path`, allowing trailing components that do not exist yet.
///
/// The input is first normalised lexically. If the whole path exists (as a
/// directory, file or non-dangling symlink) it is canonicalized directly.
/// Otherwise we walk up to the nearest existing ancestor, canonicalize that
/// (following any symlinks), and append the remaining plain components. A
/// dangling symlink along the way is an error rather than a new file target.
pub(crate) fn canonicalize_allow_missing(path: &Path) -> io::Result<PathBuf> {
    let normalized = normalize_absolute(path).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::InvalidInput,
            "path escapes the filesystem root",
        )
    })?;
    if let Ok(canon) = fs::canonicalize(&normalized) {
        return Ok(canon);
    }
    let mut missing: Vec<OsString> = Vec::new();
    let mut cur = normalized;
    loop {
        match fs::symlink_metadata(&cur) {
            Ok(_) => {
                // Exists, but canonicalize above failed: likely a dangling
                // symlink or an unreadable target. Surface that error.
                let mut base = fs::canonicalize(&cur)?;
                for name in missing.iter().rev() {
                    base.push(name);
                }
                return Ok(base);
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                let name = cur
                    .file_name()
                    .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no existing ancestor"))?
                    .to_os_string();
                missing.push(name);
                cur = cur
                    .parent()
                    .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no existing ancestor"))?
                    .to_path_buf();
            }
            Err(e) => return Err(e),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lexical_normalisation_resolves_dots() {
        assert_eq!(
            normalize_absolute(Path::new("/a/b/../c/./d")),
            Some(PathBuf::from("/a/c/d"))
        );
        assert_eq!(normalize_absolute(Path::new("/../a")), None);
    }

    #[test]
    fn canonicalize_allow_missing_canonicalizes_existing_ancestor() {
        let tmp = std::env::temp_dir();
        let canon_tmp = fs::canonicalize(&tmp).unwrap();
        let missing = tmp
            .join("kimi-tools-definitely-missing-dir")
            .join("file.txt");
        let resolved = canonicalize_allow_missing(&missing).unwrap();
        assert!(resolved.starts_with(&canon_tmp));
        assert!(resolved.ends_with("file.txt"));
    }
}
