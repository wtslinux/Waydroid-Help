//! Profile storage: one TOML file per package, versioned history, clone/delete/export/import.

use crate::config::Paths;
use crate::schema::Profile;
use anyhow::{anyhow, bail, Context, Result};
use std::path::PathBuf;

const HISTORY_KEEP: usize = 20;

pub fn valid_package(s: &str) -> bool {
    !s.is_empty() && s.len() <= 200 && !s.starts_with('.') && !s.ends_with('.') && !s.contains("..")
        && s.chars().all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '_')
}

fn file(p: &Paths, pkg: &str) -> Result<PathBuf> {
    if !valid_package(pkg) { bail!("invalid package name '{pkg}'"); }
    Ok(p.profiles.join(format!("{pkg}.toml")))
}

pub fn list(p: &Paths) -> Vec<String> {
    let mut out: Vec<String> = std::fs::read_dir(&p.profiles).into_iter().flatten().flatten()
        .filter_map(|e| e.file_name().to_str().and_then(|n| n.strip_suffix(".toml").map(String::from)))
        .filter(|n| valid_package(n)).collect();
    out.sort();
    out
}

pub fn load(p: &Paths, pkg: &str) -> Result<Profile> {
    let path = file(p, pkg)?;
    let txt = std::fs::read_to_string(&path).with_context(|| format!("no profile for {pkg}"))?;
    let prof: Profile = toml::from_str(&txt).with_context(|| format!("parsing {}", path.display()))?;
    let errs = prof.validate();
    if !errs.is_empty() { bail!("{}: {}", path.display(), errs.join("; ")); }
    Ok(prof)
}

pub fn load_text(p: &Paths, pkg: &str) -> Result<String> {
    Ok(std::fs::read_to_string(file(p, pkg)?)?)
}

/// Saves atomically; the previous revision is copied to `.history/` first (last 20 kept per package).
pub fn save(p: &Paths, prof: &mut Profile) -> Result<()> {
    let errs = prof.validate();
    if !errs.is_empty() { bail!("{}", errs.join("; ")); }
    let path = file(p, &prof.meta.package)?;
    if path.exists() {
        let ts = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let _ = std::fs::copy(&path, p.history.join(format!("{}-{ts}.toml", prof.meta.package)));
        prune_history(p, &prof.meta.package);
    }
    prof.meta.revision += 1;
    let tmp = path.with_extension("toml.tmp");
    std::fs::write(&tmp, toml::to_string_pretty(prof)?)?;
    std::fs::rename(&tmp, &path)?;
    Ok(())
}

fn prune_history(p: &Paths, pkg: &str) {
    let prefix = format!("{pkg}-");
    let mut v: Vec<PathBuf> = std::fs::read_dir(&p.history).into_iter().flatten().flatten().map(|e| e.path())
        .filter(|f| f.file_name().and_then(|n| n.to_str()).map(|n| n.starts_with(&prefix) && n.ends_with(".toml")).unwrap_or(false)).collect();
    v.sort();
    while v.len() > HISTORY_KEEP { let _ = std::fs::remove_file(v.remove(0)); }
}

pub fn history(p: &Paths, pkg: &str) -> Vec<String> {
    let prefix = format!("{pkg}-");
    let mut v: Vec<String> = std::fs::read_dir(&p.history).into_iter().flatten().flatten()
        .filter_map(|e| e.file_name().to_str().map(String::from))
        .filter(|n| n.starts_with(&prefix) && n.ends_with(".toml")).collect();
    v.sort();
    v
}

/// Restore a history entry (by file name from `history()`).
pub fn rollback(p: &Paths, pkg: &str, entry: &str) -> Result<()> {
    if !history(p, pkg).iter().any(|h| h == entry) { bail!("no such history entry"); }
    let txt = std::fs::read_to_string(p.history.join(entry))?;
    let mut prof: Profile = toml::from_str(&txt)?;
    prof.meta.package = pkg.to_string();
    save(p, &mut prof)
}

pub fn delete(p: &Paths, pkg: &str) -> Result<()> {
    let path = file(p, pkg)?;
    if !path.exists() { return Err(anyhow!("no profile for {pkg}")); }
    let ts = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let _ = std::fs::copy(&path, p.history.join(format!("{pkg}-{ts}.toml")));   // deletion is recoverable
    std::fs::remove_file(path)?;
    Ok(())
}

pub fn clone(p: &Paths, from: &str, to: &str) -> Result<()> {
    if file(p, to)?.exists() { bail!("profile {to} already exists"); }
    let mut prof = load(p, from)?;
    prof.meta.package = to.to_string();
    prof.meta.name = to.to_string();
    prof.meta.revision = 0;
    save(p, &mut prof)
}

pub fn import_text(p: &Paths, pkg_override: Option<&str>, text: &str, overwrite: bool) -> Result<String> {
    if text.len() > 1_000_000 { bail!("profile too large"); }
    let mut prof: Profile = toml::from_str(text).context("not a valid profile")?;
    if let Some(k) = pkg_override { prof.meta.package = k.to_string(); }
    if !overwrite && file(p, &prof.meta.package)?.exists() { bail!("profile {} exists (use overwrite)", prof.meta.package); }
    let name = prof.meta.package.clone();
    save(p, &mut prof)?;
    Ok(name)
}
