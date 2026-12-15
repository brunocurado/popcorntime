//! Two play() calls racing (a source switch while the first still looks for
//! peers): only the newest may survive.
use popcorntime_stream::{FileHint, Listen, StreamEngine};
#[tokio::main]
async fn main() -> anyhow::Result<()> {
  let a: Vec<String> = std::env::args().collect();
  let dir = std::env::temp_dir().join("popcorn-race");
  let e = StreamEngine::start_with(dir.clone(), Listen::TcpAndUtp).await?;
  let hint = FileHint::default();
  let (e1, e2, h1, h2, m1, m2) = (
    e.clone(),
    e.clone(),
    hint.clone(),
    hint.clone(),
    a[1].clone(),
    a[2].clone(),
  );
  let first = tokio::spawn(async move { e1.play(&m1, &h1, None, true).await });
  tokio::time::sleep(std::time::Duration::from_millis(200)).await;
  let second = tokio::spawn(async move { e2.play(&m2, &h2, None, true).await });
  let (r1, r2) = (first.await?, second.await?);
  let show = |r: &anyhow::Result<popcorntime_stream::StreamInfo>| match r {
    Ok(i) => format!("ok {}", i.file_name),
    Err(e) => format!("ERR {e}"),
  };
  println!("RACE first : {}", show(&r1));
  println!("RACE second: {}", show(&r2));
  tokio::time::sleep(std::time::Duration::from_secs(1)).await;
  println!("RACE torrents in session: {}", e.torrent_count().await);
  e.stop(false).await?;
  println!("RACE after stop: {}", e.torrent_count().await);
  Ok(())
}
