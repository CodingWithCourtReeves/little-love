use anyhow::Result;
use axum::{routing::get, Router};
use littlelove_api::{
    config::ServerConfig,
    routing::Routing,
    store::Store,
    ws::{ws_handler, AppState},
};
use std::net::SocketAddr;
use tokio::net::TcpListener;
use tracing_subscriber::prelude::*;
use tracing_subscriber::EnvFilter;

#[tokio::main]
async fn main() -> Result<()> {
    // Read config first: Sentry needs the DSN before we build the subscriber,
    // and `from_env` does no logging.
    let cfg = ServerConfig::from_env();

    // Initialize our self-hosted error reporting. The guard must live for the
    // whole of `main`, so bind it to a named variable (NOT `let _ = ...`, which
    // would drop it immediately). Absent DSN => `None` => no-op. This sends to
    // our Bugsink instance, never sentry.io.
    let _sentry_guard = cfg.sentry.as_ref().map(|sc| {
        sentry::init((
            sc.dsn.as_str(),
            sentry::ClientOptions {
                release: sentry::release_name!(),
                environment: Some(sc.environment.clone().into()),
                send_default_pii: false,
                // Single redaction chokepoint: every event (error! + panics)
                // and every breadcrumb (warn!/info!) is scrubbed of identifiers
                // and secrets before it can leave the process. See scrub.rs.
                before_send: Some(std::sync::Arc::new(|mut event| {
                    littlelove_api::scrub::scrub_event(&mut event);
                    Some(event)
                })),
                before_breadcrumb: Some(std::sync::Arc::new(|mut bc| {
                    littlelove_api::scrub::scrub_breadcrumb(&mut bc);
                    Some(bc)
                })),
                ..Default::default()
            },
        ))
    });

    // Build the tracing subscriber via the registry so we can attach the Sentry
    // layer (forwards `error!` events as Bugsink events, lower levels as
    // breadcrumbs) alongside the existing fmt + env-filter behavior.
    tracing_subscriber::registry()
        .with(
            EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| EnvFilter::new("info,littlelove_api=info")),
        )
        .with(tracing_subscriber::fmt::layer())
        .with(sentry_tracing::layer())
        .init();

    if _sentry_guard.is_some() {
        tracing::info!("error reporting enabled (self-hosted)");
    } else {
        tracing::info!("SENTRY_DSN unset; error reporting disabled");
    }

    let store = match cfg.database_url.as_deref() {
        Some(url) => Some(Store::connect(url).await?),
        None => {
            tracing::warn!("DATABASE_URL unset; running without persistence (Day-1a mode)");
            None
        }
    };
    let r2 = match cfg.r2.as_ref() {
        Some(r2cfg) => match littlelove_api::r2::R2Presigner::new(r2cfg) {
            Ok(p) => Some(p),
            Err(e) => {
                tracing::warn!("R2 presigner init failed; attachments disabled: {e}");
                None
            }
        },
        None => {
            tracing::warn!("R2_* env unset; attachments disabled");
            None
        }
    };
    let push: Option<std::sync::Arc<dyn littlelove_api::push::PushSender>> = match cfg.apns.as_ref()
    {
        Some(apnscfg) => match littlelove_api::push::ApnsSender::new(apnscfg) {
            Ok(s) => Some(std::sync::Arc::new(s)),
            Err(e) => {
                tracing::warn!("APNs sender init failed; push disabled: {e}");
                None
            }
        },
        None => {
            tracing::warn!("APNS_* env unset; push notifications disabled");
            None
        }
    };
    if cfg.turn.is_some() {
        tracing::info!("TURN configured; voice-call ICE credentials enabled");
    } else {
        tracing::warn!("TURN_* env unset; calls fall back to direct/STUN connectivity");
    }
    // Bound the Cloudflare `generate-ice-servers` call so a slow/unreachable TURN
    // endpoint can't stall the WS session that awaits it.
    let http = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(8))
        .connect_timeout(std::time::Duration::from_secs(4))
        .build()
        .unwrap_or_else(|e| {
            tracing::warn!("reqwest client build failed ({e}); using default (no timeout)");
            reqwest::Client::new()
        });
    let pending_calls = std::sync::Arc::new(littlelove_api::calls::PendingCalls::new());

    // Sweep expired held call invites periodically. Without this they only clear
    // opportunistically when the next CallInvite arrives, so a quiet server would
    // hold stale entries indefinitely.
    {
        let pending = std::sync::Arc::clone(&pending_calls);
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(std::time::Duration::from_secs(60));
            loop {
                tick.tick().await;
                pending.expire_due(std::time::Instant::now());
            }
        });
    }

    let state = AppState {
        routing: Routing::new(),
        store,
        r2,
        push,
        turn: cfg.turn.clone(),
        http,
        pending_calls,
        account_locks: std::sync::Arc::new(littlelove_api::notify::AccountLocks::new()),
        push_retry_delays: littlelove_api::notify::PUSH_RETRY_DELAYS,
    };
    let app = Router::new()
        .route("/health", get(health))
        .route("/__diag/error-test", get(littlelove_api::diag::error_test))
        .route(
            "/accounts",
            axum::routing::post(littlelove_api::accounts::create_account),
        )
        .route(
            "/accounts/by-username/:username",
            get(littlelove_api::accounts::get_account_by_username),
        )
        .route(
            "/invites/:code/preview",
            axum::routing::post(littlelove_api::invites::preview_invite),
        )
        .route(
            "/.well-known/apple-app-site-association",
            get(littlelove_api::well_known::apple_app_site_association),
        )
        .route(
            "/pair/:token",
            get(littlelove_api::well_known::pair_landing),
        )
        .route("/ws", get(ws_handler))
        .with_state(state);

    let addr: SocketAddr = format!("0.0.0.0:{}", cfg.port).parse()?;
    tracing::info!("listening on {addr}");
    let listener = TcpListener::bind(addr).await?;
    axum::serve(listener, app).await?;
    Ok(())
}

async fn health() -> &'static str {
    "ok"
}
