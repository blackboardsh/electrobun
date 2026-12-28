use electrobun::{Core, Sidecar, SidecarError, SidecarExit, SidecarStream};

fn drain(reader: &Sidecar<'_>, stream: SidecarStream, expected: &[u8]) {
    // Both streams fit into the smallest pipe, even if neither is read until EOF.
    let mut data = [0; 64];
    let mut used = 0;
    loop {
        let result = match stream {
            SidecarStream::Stdout => reader.read_stdout(&mut data[used..]),
            SidecarStream::Stderr => reader.read_stderr(&mut data[used..]),
            SidecarStream::Stdin => unreachable!(),
        };
        match result {
            Ok(n) => used += n,
            Err(SidecarError::WouldBlock) => match reader.wait_ready(stream) {
                Ok(()) | Err(SidecarError::Closed) => continue,
                Err(err) => panic!("{stream:?} wait: {err}"),
            },
            Err(SidecarError::Closed) => break,
            Err(err) => panic!("{stream:?}: {err}"),
        }
    }
    assert_eq!(&data[..used], expected);
}

fn exercise(core: &Core) {
    assert!(matches!(
        core.start_sidecar("undeclared", &[], &[]),
        Err(SidecarError::Denied)
    ));
    let reader = core.start_sidecar("reader", &["text 🐇"], &[("READER_MODE", "ok")]).unwrap();
    let other = core.start_sidecar("reader", &["linger"], &[]).unwrap();
    assert_eq!(other.wait(0), Err(SidecarError::WouldBlock));
    other.cancel().unwrap();
    other.release().unwrap();

    reader.wait_ready(SidecarStream::Stdin).unwrap();
    assert_eq!(reader.write(b"a\0b").unwrap(), 3);
    reader.close_input().unwrap();
    drain(&reader, SidecarStream::Stdout, b"a\0b");
    drain(&reader, SidecarStream::Stderr, "text 🐇ok".as_bytes());
    assert_eq!(reader.wait(5000).unwrap(), SidecarExit::Exited(17));
    reader.release().unwrap();
}

fn main() {
    let core = Core::load().unwrap();
    std::thread::scope(|scope| {
        scope.spawn(|| exercise(&core)).join().unwrap();
    });
    eprintln!("PASS packaged-parent rust");
}
