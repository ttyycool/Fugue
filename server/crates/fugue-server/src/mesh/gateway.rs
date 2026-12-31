//! Loopback only. Use the existing /t/<id> addressing understood by the
//! desktop clients and CLI. Authenticate with the destination *before* 101.
use super::*;
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path, Query, State,
    },
    http::{header, HeaderMap, StatusCode},
    response::{IntoResponse, Response},
    routing::get,
    Router,
};
use fugue_protocol::Frame;
use futures_util::{SinkExt, StreamExt};

pub fn router(mesh: Weak<Mesh>) -> Router {
    Router::new()
        .route("/t/{node}/v1/ws", get(upgrade))
        .with_state(mesh)
}
#[derive(Deserialize)]
struct Auth {
    token: Option<String>,
}
async fn upgrade(
    ws: WebSocketUpgrade,
    State(mesh): State<Weak<Mesh>>,
    Path(node): Path<Uuid>,
    headers: HeaderMap,
    Query(auth): Query<Auth>,
) -> Response {
    if headers.contains_key(header::ORIGIN) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let Some(m) = mesh.upgrade() else {
        return StatusCode::SERVICE_UNAVAILABLE.into_response();
    };
    let Some(token) = headers
        .get(header::AUTHORIZATION)
        .and_then(|h| h.to_str().ok())
        .and_then(|s| s.strip_prefix("Bearer "))
        .or(auth.token.as_deref())
    else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    if !m.table.lock().routes().any(|(id, _)| id == node) {
        return StatusCode::BAD_GATEWAY.into_response();
    }
    let Ok(slot) = m.connecting.clone().try_acquire_owned() else {
        return StatusCode::TOO_MANY_REQUESTS.into_response();
    };
    let io = stream::connect(&m, node, token).await;
    drop(slot);
    match io {
        Ok(io) => ws.on_upgrade(move |socket| bridge(socket, io)),
        Err(error) if error.is::<tokio::time::error::Elapsed>() => {
            StatusCode::GATEWAY_TIMEOUT.into_response()
        }
        Err(_) => StatusCode::UNAUTHORIZED.into_response(),
    }
}
async fn bridge(socket: WebSocket, io: tokio::io::DuplexStream) {
    let (mut output, mut input) = socket.split();
    let (mut reader, mut writer) = tokio::io::split(io);
    let incoming = async {
        while let Some(Ok(msg)) = input.next().await {
            match msg {
                Message::Binary(data) => {
                    let Ok(frame) = Frame::decode(&data) else {
                        break;
                    };
                    if frame.write_to(&mut writer).await.is_err() {
                        break;
                    }
                }
                Message::Ping(_) | Message::Pong(_) => {}
                _ => break,
            }
        }
    };
    let outgoing = async {
        while let Ok(Some(frame)) = Frame::read_from(&mut reader).await {
            let Ok(bytes) = frame.encode() else { break };
            if output.send(Message::Binary(bytes)).await.is_err() {
                break;
            }
        }
    };
    tokio::select! {
        _ = incoming => {},
        _ = outgoing => {},
    }
}
