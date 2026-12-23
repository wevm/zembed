//! Warm path operations with owned results. Match the input and schedule in workload.zig.
use std::{
    error::Error,
    hint::black_box,
    io::{Read, Seek, SeekFrom, Write},
    time::Instant,
};
use vfs::{FileSystem as _, MemoryFS};
use virtual_fs::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt, FileSystem as _, mem_fs};
use zembed::{Sandbox, sandbox};

type Result<T> = std::result::Result<T, Box<dyn Error>>;
const PATH: &str = "/work/log";
const ROUNDS: usize = 4096;
const SAMPLES: usize = 7;
const APPENDS: usize = 128;
const WINDOW: usize = 64 << 10;

enum Store {
    Zembed(Box<Sandbox>),
    Vfs(MemoryFS),
    Wasmer(mem_fs::FileSystem),
}

impl Store {
    fn open(name: &str) -> Result<Self> {
        Ok(match name {
            "zembed" => Self::Zembed(Box::new(Sandbox::create_lite(
                sandbox::Create::default().tools(vec![sandbox::fs()]),
            )?)),
            "vfs" => {
                let fs = MemoryFS::new();
                fs.create_dir("/work")?;
                Self::Vfs(fs)
            }
            "wasmer" => {
                let fs = mem_fs::FileSystem::default();
                fs.create_dir("/work".as_ref())?;
                Self::Wasmer(fs)
            }
            _ => return Err("expected zembed, vfs or wasmer".into()),
        })
    }

    async fn read(&self, offset: usize, len: usize) -> Result<Vec<u8>> {
        let at = SeekFrom::Start(offset as u64);
        match self {
            Self::Zembed(os) => Ok(os
                .fs
                .read_file(PATH.as_bytes(), Some((offset as u64, len.try_into()?)))
                .await?),
            Self::Vfs(fs) => {
                let mut file = fs.open_file(PATH)?;
                file.seek(at)?;
                let mut bytes = vec![0; len];
                file.read_exact(&mut bytes)?;
                Ok(bytes)
            }
            Self::Wasmer(fs) => {
                let mut file = fs.new_open_options().read(true).open(PATH)?;
                file.seek(at).await?;
                // Tokio can initialize the result directly, without a zero-fill pass.
                let mut bytes = Vec::with_capacity(len);
                let mut range = file.take(len as u64);
                while bytes.len() < len {
                    if range.read_buf(&mut bytes).await? == 0 {
                        return Err("short read".into());
                    }
                }
                Ok(bytes)
            }
        }
    }

    async fn write(&self, data: &[u8], append: bool) -> Result<()> {
        match self {
            Self::Zembed(os) => {
                let commit = if append {
                    os.fs.append_file(PATH.as_bytes(), data).await?
                } else {
                    os.fs
                        .write_file(PATH.as_bytes(), data, sandbox::files::Mode::Replace)
                        .await?
                };
                assert!(matches!(commit, sandbox::files::Commit::Committed { .. }));
            }
            Self::Vfs(fs) => {
                // Dropping a MemoryFS writer publishes it. An extra flush copies the file twice.
                let mut file = if append {
                    fs.append_file(PATH)?
                } else {
                    fs.create_file(PATH)?
                };
                file.write_all(data)?;
            }
            Self::Wasmer(fs) => {
                fs.new_open_options()
                    .write(true)
                    .create(true)
                    .append(append)
                    .truncate(!append)
                    .open(PATH)?
                    .write_all(data)
                    .await?;
            }
        }
        Ok(())
    }

    async fn size(&self) -> Result<usize> {
        Ok(match self {
            Self::Zembed(os) => os.fs.read_file(PATH.as_bytes(), None).await?.len(),
            Self::Vfs(fs) => fs.metadata(PATH)?.len.try_into()?,
            Self::Wasmer(fs) => fs.metadata(PATH.as_ref())?.len.try_into()?,
        })
    }
}

fn report(name: &str, size: usize, op: &str, mut times: [f64; SAMPLES]) -> std::io::Result<()> {
    times.sort_by(f64::total_cmp);
    writeln!(
        std::io::stdout(),
        "{name} {} {op} {:.1} ns/op",
        size >> 10,
        times[SAMPLES / 2]
    )
}

async fn reads(store: &Store, name: &str, data: &[u8]) -> Result<()> {
    for (op, len, shift) in [
        ("read-64", 64, 0),
        ("read-64k", WINDOW, 0),
        ("shift-64k", WINDOW, 1),
        ("copy-64k", WINDOW, 0),
    ] {
        let windows = (data.len() - shift) / len;
        if windows == 0 || (op == "copy-64k" && name != "zembed") {
            continue;
        }
        let mut times = [0.0; SAMPLES];
        for sample in 0..=SAMPLES {
            let start = Instant::now();
            for n in 0..ROUNDS {
                let offset = n * 7919 % windows * len + shift;
                let expected = &data[offset..offset + len];
                let result = if op == "copy-64k" {
                    expected.to_vec()
                } else {
                    store.read(offset, len).await?
                };
                if sample == 0 {
                    assert!(result == expected, "{op} at {offset}");
                }
                black_box(result);
            }
            if sample != 0 {
                times[sample - 1] =
                    start.elapsed().as_secs_f64() * 1e9 / f64::from(u32::try_from(ROUNDS)?);
            }
        }
        report(name, data.len(), op, times)?;
    }
    Ok(())
}

async fn writes(store: &Store, name: &str, data: &[u8]) -> Result<()> {
    let mut other = data.to_vec();
    other.reverse();
    for (op, rounds) in [
        ("replace", (64 << 20) / data.len() + 1),
        ("append-64", APPENDS),
    ] {
        let mut times = [0.0; SAMPLES];
        for sample in 0..=SAMPLES {
            store.write(data, false).await?;
            let start = Instant::now();
            for i in 0..rounds {
                if op == "replace" {
                    store
                        .write(if i % 2 == 0 { &other } else { data }, false)
                        .await?;
                } else {
                    store.write(&data[i * 64..][..64], true).await?;
                }
            }
            let elapsed = start.elapsed();
            if sample != 0 {
                times[sample - 1] = elapsed.as_secs_f64() * 1e9 / f64::from(u32::try_from(rounds)?);
            }
            let expected = if op == "replace" { &other[..] } else { data };
            assert!(store.read(0, data.len()).await? == expected);
            if op == "append-64" {
                assert!(store.read(data.len(), rounds * 64).await? == data[..rounds * 64]);
                assert_eq!(store.size().await?, data.len() + rounds * 64);
            } else {
                assert_eq!(store.size().await?, data.len());
            }
        }
        report(name, data.len(), op, times)?;
    }
    Ok(())
}

fn main() -> Result<()> {
    let name = std::env::args().nth(1).ok_or("missing backend name")?;
    // One executor for the entire trial. Wasmer polls its in-memory files on this thread.
    futures::executor::block_on(async {
        for size in [WINDOW, 8 << 20] {
            let mut data = vec![b'x'; size];
            for (i, line) in data.as_chunks_mut::<64>().0.iter_mut().enumerate() {
                write!(&mut line[..], "A{i:08x}")?;
                line[63] = b'\n';
            }
            let store = Store::open(&name)?;
            if let Store::Zembed(os) = &store {
                os.fs
                    .write_file(PATH.as_bytes(), &data, sandbox::files::Mode::Create)
                    .await?;
            } else {
                store.write(&data, false).await?;
            }
            reads(&store, &name, &data).await?;
            writes(&store, &name, &data).await?;
        }
        Ok(())
    })
}
