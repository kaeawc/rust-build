use crate::backend::DbArgs;
use crate::tlsargs::ServerTls;
use std::sync::Arc;
use std::time::Duration;

#[derive(clap::Args)]
pub(crate) struct Args {
    /// Address to listen on.
    #[arg(long, env = "RB_ADDR", default_value = "127.0.0.1:8080")]
    addr: String,
    /// HMAC secret for `/api/token` and `/api/me`.
    #[arg(long, env = "RB_TOKEN_SECRET", default_value = "dev-secret-change-me", hide_env_values = true)]
    token_secret: String,
    /// Grace period for in-flight requests on shutdown.
    #[arg(long, value_parser = super::duration, default_value = "10s")]
    shutdown_timeout: Duration,
    /// Apply pending migrations before serving (needs --database-url).
    #[arg(long, env = "RB_MIGRATE_ON_BOOT")]
    migrate: bool,
    /// Run background job workers in this process (Postgres-backed with --database-url).
    #[arg(long, env = "RB_JOBS")]
    jobs: bool,
    /// Start the in-memory user store with this many generated users (`user-1` …), for
    /// benchmarks and profiles against production-sized state. Not with --database-url.
    #[arg(long, value_name = "N", conflicts_with = "database_url")]
    seed_users: Option<usize>,
    /// How long `/api/users` pages stay cached; `0s` turns that cache off.
    #[arg(long, value_parser = super::duration, default_value = "30s")]
    users_cache_ttl: Duration,
    #[command(flatten)]
    db: DbArgs,
    #[command(flatten)]
    tls: ServerTls,
}

pub(crate) async fn run(a: Args) -> anyhow::Result<()> {
    let clock: rb_core::clock::SharedClock = Arc::new(rb_core::clock::System);
    let tls = a.tls.config(&[rb_tls::ALPN_H2, rb_tls::ALPN_HTTP11])?;

    if a.migrate {
        let applied = crate::backend::migrator(&a.db, false)?.up_all().await?;
        tracing::info!(?applied, "migrations applied");
    }
    // Independent startup work in parallel (Go's bootResources errgroup).
    let (cache, job_store) = tokio::try_join!(crate::backend::cache(&a.db), async {
        if a.jobs { crate::backend::job_store(&a.db, clock.clone()).await.map(Some) } else { Ok(None) }
    })?;
    let metrics = Arc::new(rb_telemetry::metrics::Metrics::new("rb", env!("CARGO_PKG_VERSION")));
    let job_metrics = job_store.as_ref().map(|_| metrics.with_registry(rb_jobs::JobMetrics::register));
    let jobs = job_store.clone().zip(job_metrics.clone()).map(|(s, m)| rb_jobs::Client::new(s, clock.clone()).with_metrics(m));

    let state = rb_server::AppState::new(rb_server::Config {
        token_secret: a.token_secret.into_bytes(),
        store: match a.seed_users {
            Some(n) => Arc::new(rb_server::MemoryStore::generated(n)),
            None => crate::backend::user_store(&a.db)?,
        },
        users_cache_ttl: a.users_cache_ttl,
        cache,
        clock: clock.clone(),
        jobs,
        metrics,
        ..Default::default()
    });
    #[cfg(feature = "web")]
    let app = rb_server::router_with_fallback(state.clone(), rb_web::router());
    #[cfg(not(feature = "web"))]
    let app = rb_server::router(state.clone());
    let listener = tokio::net::TcpListener::bind(&a.addr).await?;
    let scheme = if tls.is_some() { "https" } else { "http" };
    tracing::info!(
        addr = %listener.local_addr()?,
        postgres = a.db.database_url.is_some(),
        valkey = a.db.valkey_url.is_some(),
        jobs = a.jobs,
        "listening on {scheme}://{} (h1 + h2{})",
        listener.local_addr()?,
        if tls.is_some() { "" } else { "c" }
    );

    let (stop_tx, stop_rx) = tokio::sync::watch::channel(false);
    let stopped = move || {
        let mut rx = stop_rx.clone();
        async move {
            let _ = rx.wait_for(|s| *s).await;
        }
    };
    let worker =
        job_store.zip(job_metrics).map(|(store, m)| tokio::spawn(super::jobs::runner(store, clock.clone()).metrics(m).run(stopped())));

    let shutdown = {
        let state = state.clone();
        async move {
            rb_server::shutdown_signal().await;
            tracing::info!("shutdown requested; failing readiness and draining");
            state.set_shutting_down();
            let _ = stop_tx.send(true);
        }
    };
    rb_server::serve(listener, app, rb_server::ServeOptions { tls, shutdown_timeout: a.shutdown_timeout, ..Default::default() }, shutdown)
        .await?;
    if let Some(w) = worker {
        let _ = w.await;
    }
    Ok(())
}
