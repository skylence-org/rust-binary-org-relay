//! SEP-2640 skills extension: the herdr agent-org role skills are served from
//! this binary (skills/list, skills/get, skill:// resources), the same way
//! binary-skyline serves its loop skills. `skills/<name>/SKILL.md` at the
//! repo root is compiled in with `include_str!`, so the skills version with
//! the relay they describe and need no install path. herdr-setup is NOT here:
//! it installs this daemon, so it cannot be served by it.
//!
//! Each directory is named after its frontmatter `name`: hosts refuse a
//! skill whose URI does not end in that name. The entry `skills/list` returns must equal the file's own frontmatter:
//! hosts compare the two and refuse a mismatch.

use std::sync::OnceLock;

use rmcp::model::{Resource, Skill, SkillFrontmatter, SkillResource, SkillResources};

pub struct EmbeddedSkill {
    pub name: &'static str,
    pub text: &'static str,
}

/// Adding a skill = one directory under `skills/` plus one row here; the
/// drift test fails if the two disagree.
pub static EMBEDDED: [EmbeddedSkill; 7] = [
    EmbeddedSkill { name: "herdr-orchestrator", text: include_str!("../skills/herdr-orchestrator/SKILL.md") },
    EmbeddedSkill { name: "herdr-worker", text: include_str!("../skills/herdr-worker/SKILL.md") },
    EmbeddedSkill { name: "herdr-replacer", text: include_str!("../skills/herdr-replacer/SKILL.md") },
    EmbeddedSkill { name: "architect", text: include_str!("../skills/architect/SKILL.md") },
    EmbeddedSkill { name: "herdr-fleet", text: include_str!("../skills/herdr-fleet/SKILL.md") },
    EmbeddedSkill { name: "herdr-control", text: include_str!("../skills/herdr-control/SKILL.md") },
    EmbeddedSkill { name: "herdr-org-audit", text: include_str!("../skills/herdr-org-audit/SKILL.md") },
];

pub fn skill_uri(name: &str) -> String {
    format!("skill://{name}/SKILL.md")
}

pub struct CatalogEntry {
    pub skill: Skill,
    pub text: &'static str,
}

/// Parse the leading `---` YAML block into rmcp's frontmatter. `name` and
/// `description` are required strings; other keys ride along as extra fields.
pub fn parse_frontmatter(text: &str) -> Result<SkillFrontmatter, String> {
    let rest = text
        .strip_prefix("---\n")
        .ok_or("SKILL.md does not start with a `---` frontmatter block")?;
    let end = rest
        .find("\n---\n")
        .ok_or("SKILL.md frontmatter block is not closed by `---`")?;
    let map: serde_yaml::Mapping =
        serde_yaml::from_str(&rest[..end]).map_err(|e| format!("frontmatter is not YAML: {e}"))?;
    let mut name = None;
    let mut description = None;
    let mut extra = serde_json::Map::new();
    for (key, value) in map {
        let serde_yaml::Value::String(key) = key else {
            return Err("frontmatter key is not a string".to_owned());
        };
        match (key.as_str(), value) {
            ("name", serde_yaml::Value::String(v)) => name = Some(v),
            ("description", serde_yaml::Value::String(v)) => description = Some(v),
            ("name" | "description", _) => return Err(format!("frontmatter `{key}` is not a string")),
            (_, value) => {
                let json = serde_json::to_value(value)
                    .map_err(|e| format!("frontmatter `{key}` is not JSON: {e}"))?;
                extra.insert(key, json);
            }
        }
    }
    let mut fm = SkillFrontmatter::new(
        name.ok_or("frontmatter lacks `name`")?,
        description.ok_or("frontmatter lacks `description`")?,
    );
    for (k, v) in extra {
        fm = fm.with_field(k, v);
    }
    Ok(fm)
}

fn build_catalog() -> Vec<CatalogEntry> {
    EMBEDDED
        .iter()
        .map(|e| {
            let frontmatter = parse_frontmatter(e.text)
                .unwrap_or_else(|err| panic!("embedded skill {} is malformed: {err}", e.name));
            let uri = skill_uri(e.name);
            let skill = Skill::new(
                uri.clone(),
                frontmatter,
                SkillResources::Files(vec![SkillResource::from_bytes(uri, e.text.as_bytes())]),
            );
            CatalogEntry { skill, text: e.text }
        })
        .collect()
}

pub fn catalog() -> &'static [CatalogEntry] {
    static CATALOG: OnceLock<Vec<CatalogEntry>> = OnceLock::new();
    CATALOG.get_or_init(build_catalog)
}

pub fn skills() -> Vec<Skill> {
    catalog().iter().map(|e| e.skill.clone()).collect()
}

pub fn find(uri: &str) -> Option<&'static CatalogEntry> {
    catalog().iter().find(|e| e.skill.uri == uri)
}

pub fn resources() -> Vec<Resource> {
    catalog()
        .iter()
        .map(|e| {
            Resource::new(e.skill.uri.clone(), e.skill.frontmatter.name.clone())
                .with_description(e.skill.frontmatter.description.clone())
                .with_mime_type("text/markdown")
        })
        .collect()
}

pub fn read(uri: &str) -> Option<&'static str> {
    find(uri).map(|e| e.text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_skill_parses_and_is_served() {
        assert_eq!(catalog().len(), EMBEDDED.len());
        for e in &EMBEDDED {
            let uri = skill_uri(e.name);
            assert_eq!(read(&uri), Some(e.text), "{uri} must serve its exact bytes");
            assert!(find(&uri).is_some());
        }
        assert_eq!(resources().len(), EMBEDDED.len());
        assert!(read("skill://nope/SKILL.md").is_none());
    }

    #[test]
    fn table_matches_the_skills_directory() {
        let dir = concat!(env!("CARGO_MANIFEST_DIR"), "/skills");
        let mut on_disk: Vec<String> = std::fs::read_dir(dir)
            .expect("skills/ exists")
            .filter_map(|d| d.ok())
            .filter(|d| d.path().join("SKILL.md").is_file())
            .map(|d| d.file_name().to_string_lossy().into_owned())
            .collect();
        on_disk.sort();
        let mut table: Vec<String> = EMBEDDED.iter().map(|e| e.name.to_owned()).collect();
        table.sort();
        assert_eq!(on_disk, table, "skills/ and EMBEDDED disagree");
    }

    #[test]
    fn listed_frontmatter_equals_the_files_own() {
        for e in &EMBEDDED {
            let parsed = parse_frontmatter(e.text).unwrap();
            let served = &find(&skill_uri(e.name)).unwrap().skill.frontmatter;
            assert_eq!(
                serde_json::to_value(&parsed).unwrap(),
                serde_json::to_value(served).unwrap(),
                "{}",
                e.name
            );
        }
    }
}
