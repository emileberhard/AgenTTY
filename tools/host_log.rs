use std::fs::{self, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;

const LIMIT: usize = 256 * 1024;

pub fn append(path: &Path, event: &[u8]) -> io::Result<()> {
    let mut file = OpenOptions::new()
        .read(true)
        .append(true)
        .create(true)
        .mode(0o600)
        .open(path)?;
    file.lock()?;
    let metadata = file.metadata()?;
    let entry = fs::symlink_metadata(path)?;
    if !entry.is_file()
        || metadata.nlink() != 1
        || entry.ino() != metadata.ino()
        || entry.dev() != metadata.dev()
    {
        return Err(io::Error::other("expected a regular log file"));
    }
    let event = if event.len() > LIMIT / 2 {
        b"oversized log entry omitted\n".as_slice()
    } else {
        event
    };
    if metadata.len() > (LIMIT - event.len()) as u64 {
        let start = metadata.len().saturating_sub((LIMIT / 2) as u64);
        file.seek(SeekFrom::Start(start - 1))?;
        let mut tail = Vec::new();
        (&file)
            .take((LIMIT / 2 + 1) as u64)
            .read_to_end(&mut tail)?;
        file.set_len(0)?;
        if let Some(newline) = tail.iter().position(|byte| *byte == b'\n') {
            file.write_all(&tail[newline + 1..])?;
        }
    }
    file.write_all(event)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_complete_recent_lines_even_after_an_oversized_legacy_entry() {
        let path = std::env::temp_dir().join(format!("host-log-{}", std::process::id()));
        let mut file = std::fs::File::create_new(&path).unwrap();
        file.write_all(&vec![b'x'; LIMIT * 2]).unwrap();
        file.write_all(b"\nrecent\n").unwrap();
        append(&path, b"latest\n").unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"recent\nlatest\n");
        append(&path, &vec![b'x'; LIMIT + 1]).unwrap();
        assert!(file.metadata().unwrap().len() <= LIMIT as u64);
        fs::remove_file(path).unwrap();
    }
}
