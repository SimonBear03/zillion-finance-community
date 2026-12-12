use std::collections::HashSet;
use zillion_finance::catalog::{OPS, manifest, schema};

#[test]
fn every_tool_has_a_distinct_id_and_closed_valid_input_schema() {
    let publication = manifest();
    let entries = publication["operations"].as_array().unwrap();
    let mut names = HashSet::new();
    assert_eq!(OPS.len(), entries.len());
    for (operation, entry) in OPS.iter().zip(entries) {
        assert!(names.insert(entry["mcp_name"].as_str().unwrap()));
        assert_eq!(entry["input_schema"], schema(operation));
        let validator = jsonschema::options()
            .should_validate_formats(true)
            .build(&schema(operation))
            .unwrap();
        assert!(!validator.is_valid(&serde_json::json!({"account_override":"somebody-else"})));
        assert_eq!(
            entry["effect"],
            if operation.write { "write" } else { "read" }
        );
    }
}
