//! `elide-tern-broker grpc PORT`: gRPC calls to an Android emulator on loopback, over stdio. The
//! Android helper runs on Elide, whose `node:http2` has no client.
//!
//! Both directions carry `u32le length` frames. The first one in is the bearer token, which stays
//! out of the process arguments; every other one is `u8 kind`, `u32le call` and a payload. The
//! bridge ends with its input, so it cannot outlive the helper.
use bytes::{Buf, Bytes, BytesMut};
use h2::{
  Reason, RecvStream, SendStream,
  client::{self, ResponseFuture, SendRequest},
};
use http::{HeaderMap, Request, StatusCode};
use std::{collections::HashMap, io, net::Ipv4Addr};
use tokio::{
  io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt},
  net::TcpStream,
  sync::mpsc,
};

/// In: starts a call; the payload is the method's path.
const OPEN: u8 = 1;
/// Both ways: one protobuf message.
const MESSAGE: u8 = 2;
/// In: no more messages for this call.
const END: u8 = 3;
/// In: drops the call; nothing more is sent for it.
const CANCEL: u8 = 4;
/// Out: the call's end; an `i32le` gRPC status (`TRANSPORT` when there was none) and its text.
const DONE: u8 = 5;
const TRANSPORT: i32 = -1;
/// Requests are input events and clipboard text.
const MAX_INPUT: usize = 16 << 20;
/// Holds a full-size screenshot, so one is not sent in window-sized steps.
const WINDOW: u32 = 8 << 20;

type Frame = (u8, u32, Bytes);
type Failure = (i32, String);

enum Command {
  Message(Bytes),
  End,
  Cancel,
}

pub fn run(port: &str) -> Result<(), String> {
  let port = port.parse().map_err(|_| "The gRPC port is a number up to 65535")?;
  let runtime = tokio::runtime::Builder::new_current_thread()
    .enable_io()
    .build()
    .map_err(|error| error.to_string())?;
  let result = runtime.block_on(async {
    let stream = TcpStream::connect((Ipv4Addr::LOCALHOST, port))
      .await
      .map_err(|error| format!("Cannot connect to the emulator: {error}"))?;
    let _ = stream.set_nodelay(true);
    bridge(stream, tokio::io::stdin(), tokio::io::stdout()).await
  });
  // A read of stdin may still block a thread.
  runtime.shutdown_background();
  result
}

/// Serves calls until `input` ends (`Ok`) or the emulator's connection does (`Err`).
async fn bridge<S, I, O>(stream: S, mut input: I, output: O) -> Result<(), String>
where
  S: AsyncRead + AsyncWrite + Unpin,
  I: AsyncRead + Unpin,
  O: AsyncWrite + Unpin,
{
  let Some(token) = read(&mut input).await? else {
    return Ok(());
  };
  let authorization = [b"Bearer ", &token[..]].concat();
  let (client, connection) = client::Builder::new()
    .initial_window_size(WINDOW)
    .initial_connection_window_size(2 * WINDOW)
    .enable_push(false)
    .handshake::<_, Bytes>(stream)
    .await
    .map_err(|error| error.to_string())?;
  // One frame waits at most: a slow reader holds the emulator back instead of seeing old frames.
  let (out, frames) = mpsc::channel(1);
  tokio::select! {
    result = dispatch(input, client, &authorization, out) => result,
    result = connection => Err(result.err().map_or("The emulator closed the connection".into(), |error| error.to_string())),
    // The helper is gone.
    _ = write(frames, output) => Ok(()),
  }
}

async fn read(input: &mut (impl AsyncRead + Unpin)) -> Result<Option<Bytes>, String> {
  let length = match input.read_u32_le().await {
    Ok(length) => length as usize,
    Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => return Ok(None),
    Err(error) => return Err(error.to_string()),
  };
  if length > MAX_INPUT {
    return Err(format!("A {length}-byte request exceeds the limit"));
  }
  let mut frame = vec![0; length];
  input.read_exact(&mut frame).await.map_err(|error| error.to_string())?;
  Ok(Some(frame.into()))
}

async fn write(mut frames: mpsc::Receiver<Frame>, mut output: impl AsyncWrite + Unpin) -> io::Result<()> {
  while let Some((kind, call, payload)) = frames.recv().await {
    let mut head = [0; 9];
    head[..4].copy_from_slice(&(payload.len() as u32 + 5).to_le_bytes());
    head[4] = kind;
    head[5..].copy_from_slice(&call.to_le_bytes());
    output.write_all(&head).await?;
    output.write_all(&payload).await?;
    output.flush().await?;
  }
  Ok(())
}

async fn dispatch(
  mut input: impl AsyncRead + Unpin,
  client: SendRequest<Bytes>,
  authorization: &[u8],
  out: mpsc::Sender<Frame>,
) -> Result<(), String> {
  let mut calls: HashMap<u32, mpsc::UnboundedSender<Command>> = HashMap::new();
  while let Some(mut frame) = read(&mut input).await? {
    if frame.len() < 5 {
      return Err("Truncated request frame".into());
    }
    let (kind, call) = (frame.get_u8(), frame.get_u32_le());
    let command = match kind {
      OPEN => {
        let path = std::str::from_utf8(&frame).map_err(|error| error.to_string())?;
        let request = Request::post(format!("http://127.0.0.1{path}"))
          .header("content-type", "application/grpc")
          .header("te", "trailers")
          .header("authorization", authorization)
          .body(())
          .map_err(|error| error.to_string())?;
        let (send, commands) = mpsc::unbounded_channel();
        calls.retain(|_, call| !call.is_closed());
        calls.insert(call, send);
        tokio::spawn(serve(client.clone(), request, commands, call, out.clone()));
        continue;
      }
      MESSAGE => Command::Message(frame),
      END => Command::End,
      CANCEL => Command::Cancel,
      _ => return Err(format!("Unknown request kind {kind}")),
    };
    // The emulator may have ended the call already.
    if let Some(send) = calls.get(&call) {
      let _ = send.send(command);
    }
  }
  Ok(())
}

async fn serve(
  client: SendRequest<Bytes>,
  request: Request<()>,
  commands: mpsc::UnboundedReceiver<Command>,
  call: u32,
  out: mpsc::Sender<Frame>,
) {
  let (code, text) = match exchange(client, request, commands, call, &out).await {
    Ok(true) => (0, String::new()),
    Ok(false) => return,
    Err(failure) => failure,
  };
  let payload = [&code.to_le_bytes(), text.as_bytes()].concat();
  let _ = out.send((DONE, call, payload.into())).await;
}

fn transport(error: h2::Error) -> Failure {
  (TRANSPORT, error.to_string())
}

/// Sends and receives at once; `Ok(false)` once cancelled.
async fn exchange(
  client: SendRequest<Bytes>,
  request: Request<()>,
  mut commands: mpsc::UnboundedReceiver<Command>,
  call: u32,
  out: &mpsc::Sender<Frame>,
) -> Result<bool, Failure> {
  let mut client = client.ready().await.map_err(transport)?;
  let (response, mut send) = client.send_request(request, false).map_err(transport)?;
  let receive = receive(response, call, out);
  tokio::pin!(receive);
  let mut sending = true;
  loop {
    tokio::select! {
      // Messages already queued go out before a finished call returns.
      biased;
      command = commands.recv() => match command {
        Some(Command::Message(message)) if sending => sending = post(&mut send, message),
        Some(Command::End) if sending => {
          let _ = send.send_data(Bytes::new(), true);
          sending = false;
        }
        Some(Command::Message(_) | Command::End) => {}
        Some(Command::Cancel) | None => {
          send.send_reset(Reason::CANCEL);
          return Ok(false);
        }
      },
      result = &mut receive => return result.map(|()| true),
    }
  }
}

/// Whether the call still takes messages; `receive` reports why it does not.
fn post(send: &mut SendStream<Bytes>, message: Bytes) -> bool {
  let mut framed = BytesMut::with_capacity(5 + message.len());
  framed.extend_from_slice(&[0]);
  framed.extend_from_slice(&(message.len() as u32).to_be_bytes());
  framed.extend_from_slice(&message);
  send.send_data(framed.freeze(), false).is_ok()
}

async fn receive(response: ResponseFuture, call: u32, out: &mpsc::Sender<Frame>) -> Result<(), Failure> {
  let response = response.await.map_err(transport)?;
  if response.status() != StatusCode::OK {
    return Err((TRANSPORT, format!("HTTP {}", response.status().as_u16())));
  }
  // A call without messages may carry its status in the headers.
  let early = status(response.headers());
  if let Some(Err(failure)) = early {
    return Err(failure);
  }
  let mut body: RecvStream = response.into_body();
  let mut pending = BytesMut::new();
  while let Some(chunk) = body.data().await {
    let chunk = chunk.map_err(transport)?;
    pending.extend_from_slice(&chunk);
    while pending.len() >= 5 {
      let length = u32::from_be_bytes([pending[1], pending[2], pending[3], pending[4]]) as usize;
      if pending[0] != 0 {
        return Err((TRANSPORT, "Compressed gRPC messages are not supported".into()));
      }
      if pending.len() < 5 + length {
        break;
      }
      pending.advance(5);
      let message = pending.split_to(length).freeze();
      if out.send((MESSAGE, call, message)).await.is_err() {
        return Ok(());
      }
    }
    let _ = body.flow_control().release_capacity(chunk.len());
  }
  let trailers = body.trailers().await.map_err(transport)?;
  trailers
    .as_ref()
    .and_then(status)
    .or(early)
    .unwrap_or_else(|| Err((TRANSPORT, "The stream closed without a status".into())))
}

fn status(headers: &HeaderMap) -> Option<Result<(), Failure>> {
  let code = headers.get("grpc-status")?.to_str().ok()?.parse().unwrap_or(TRANSPORT);
  if code == 0 {
    return Some(Ok(()));
  }
  let text = headers
    .get("grpc-message")
    .map(|value| String::from_utf8_lossy(value.as_bytes()).into_owned());
  Some(Err((code, text.unwrap_or_default())))
}

#[cfg(test)]
mod tests {
  use super::*;
  use http::Response;
  use tokio::io::{DuplexStream, duplex};

  /// An emulator that streams two messages split across HTTP/2 frames, refuses `/refuse`, and
  /// answers `/hang` with one message and nothing more.
  async fn emulator(stream: DuplexStream) {
    let mut connection = h2::server::handshake(stream).await.unwrap();
    while let Some(Ok((request, mut respond))) = connection.accept().await {
      assert_eq!(request.headers()["authorization"], "Bearer secret");
      tokio::spawn(async move {
        let path = request.uri().path().to_owned();
        if path == "/refuse" {
          let headers = Response::builder()
            .header("grpc-status", "12")
            .header("grpc-message", "no%20method");
          respond.send_response(headers.body(()).unwrap(), true).unwrap();
          return;
        }
        let mut body = request.into_body();
        let mut received = BytesMut::new();
        let mut send = respond.send_response(Response::new(()), false).unwrap();
        if path == "/hang" {
          send.send_data(Bytes::from_static(b"\0\0\0\0\x01h"), false).unwrap();
          std::future::pending::<()>().await;
        }
        while let Some(chunk) = body.data().await {
          received.extend_from_slice(&chunk.unwrap());
        }
        assert_eq!(&received[..], b"\0\0\0\0\x02hi");
        for part in [&b"\0\0"[..], b"\0\0\x03on", b"e\0\0\0\0\0"] {
          send.send_data(Bytes::copy_from_slice(part), false).unwrap();
        }
        let mut trailers = HeaderMap::new();
        trailers.insert("grpc-status", "0".parse().unwrap());
        send.send_trailers(trailers).unwrap();
      });
    }
  }

  async fn ask(input: &mut DuplexStream, kind: u8, call: u32, payload: &[u8]) {
    input.write_u32_le(payload.len() as u32 + 5).await.unwrap();
    input.write_u8(kind).await.unwrap();
    input.write_u32_le(call).await.unwrap();
    input.write_all(payload).await.unwrap();
  }

  async fn answer(output: &mut DuplexStream) -> (u8, u32, Vec<u8>) {
    let mut frame = read(output).await.unwrap().unwrap();
    (frame.get_u8(), frame.get_u32_le(), frame.to_vec())
  }

  fn exercise<F: Future<Output = ()>>(
    test: impl FnOnce(DuplexStream, DuplexStream, tokio::task::JoinHandle<()>) -> F,
    ended: impl FnOnce(Result<(), String>),
  ) {
    let runtime = tokio::runtime::Builder::new_current_thread().build().unwrap();
    runtime.block_on(async {
      let (near, far) = duplex(64);
      let (mut input, bridge_input) = duplex(64);
      let (bridge_output, output) = duplex(64);
      let server = tokio::spawn(emulator(far));
      let bridge = tokio::spawn(bridge(near, bridge_input, bridge_output));
      input.write_u32_le(6).await.unwrap();
      input.write_all(b"secret").await.unwrap();
      test(input, output, server).await;
      ended(bridge.await.unwrap());
    });
  }

  #[test]
  fn carries_messages_statuses_and_cancels() {
    exercise(
      |mut input, mut output, _server| async move {
        ask(&mut input, OPEN, 1, b"/echo").await;
        ask(&mut input, MESSAGE, 1, b"hi").await;
        ask(&mut input, END, 1, b"").await;
        assert_eq!(answer(&mut output).await, (MESSAGE, 1, b"one".to_vec()));
        assert_eq!(answer(&mut output).await, (MESSAGE, 1, Vec::new()));
        assert_eq!(answer(&mut output).await, (DONE, 1, vec![0; 4]));
        ask(&mut input, OPEN, 2, b"/refuse").await;
        assert_eq!(answer(&mut output).await, (DONE, 2, b"\x0c\0\0\0no%20method".to_vec()));
        // A cancelled call says nothing more, before or after its END; the next one still works.
        ask(&mut input, OPEN, 3, b"/hang").await;
        assert_eq!(answer(&mut output).await, (MESSAGE, 3, b"h".to_vec()));
        ask(&mut input, END, 3, b"").await;
        ask(&mut input, CANCEL, 3, b"").await;
        ask(&mut input, OPEN, 4, b"/refuse").await;
        assert_eq!(answer(&mut output).await.1, 4);
      },
      // `input` ended with calls behind it.
      |result| assert_eq!(result, Ok(())),
    );
  }

  #[test]
  fn ends_when_the_emulator_goes() {
    exercise(
      |mut input, mut output, server| async move {
        ask(&mut input, OPEN, 1, b"/hang").await;
        assert_eq!(answer(&mut output).await.0, MESSAGE);
        server.abort();
        // Held open: only the lost connection may end the bridge.
        std::mem::forget(input);
        std::mem::forget(output);
      },
      |result| assert!(result.is_err()),
    );
  }
}
