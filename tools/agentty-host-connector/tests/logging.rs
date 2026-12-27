#![cfg(target_os = "macos")]

use std::fs::{self, File};
use std::process::Command;

#[test]
fn binary_update_under_legacy_launchd_routes_errors_to_the_bounded_log() {
    let root = std::env::temp_dir().join(format!("connector-test-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let logs = root.join("logs");
    fs::create_dir(&logs).unwrap();
    let config = root.join("config/host-connector.json");
    fs::create_dir(config.parent().unwrap()).unwrap();
    fs::write(&config, "{}").unwrap();
    let log = logs.join("host-connector.log");
    fs::write(&log, vec![b'x'; 256 * 1024]).unwrap();
    let stdout = logs.join("host-connector.stdout.log");
    let stderr = logs.join("host-connector.stderr.log");
    let status = Command::new(env!("CARGO_BIN_EXE_agentty-host-connector"))
        .env_clear()
        .arg("--config")
        .arg(config)
        .stdout(File::create_new(&stdout).unwrap())
        .stderr(File::create_new(&stderr).unwrap())
        .status()
        .unwrap();
    assert!(!status.success());
    assert_eq!(fs::metadata(stdout).unwrap().len(), 0);
    assert_eq!(fs::metadata(stderr).unwrap().len(), 0);
    let output = fs::read_to_string(log).unwrap();
    assert!(output.len() <= 256 * 1024);
    assert!(output.contains("connector exited"));
    fs::remove_dir_all(root).unwrap();
}
