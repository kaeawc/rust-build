//! User storage behind a trait so handlers don't care where users live. [`MemoryStore`] backs
//! tests, demos and the desktop app's embedded server.

use rb_core::clock::lock;
use serde::{Deserialize, Serialize};
use std::sync::Mutex;

pub use rb_core::cache::BoxFut;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS), ts(export))]
pub struct User {
    pub id: i64,
    pub name: String,
}

#[derive(Clone, Debug, Deserialize)]
#[cfg_attr(feature = "ts", derive(ts_rs::TS), ts(export))]
pub struct NewUser {
    pub name: String,
}

#[derive(Debug)]
pub struct StoreError(pub String);

impl std::fmt::Display for StoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

pub trait UserStore: Send + Sync + 'static {
    /// Up to `limit` users with `id > after`, ascending by id.
    fn list(&self, after: Option<i64>, limit: usize) -> BoxFut<'_, Result<Vec<User>, StoreError>>;
    fn create(&self, user: NewUser) -> BoxFut<'_, Result<User, StoreError>>;
    fn ping(&self) -> BoxFut<'_, Result<(), StoreError>>;
}

#[derive(Default)]
pub struct MemoryStore {
    users: Mutex<Vec<User>>,
}

impl MemoryStore {
    pub fn seeded(names: &[&str]) -> Self {
        let users = names.iter().zip(1..).map(|(n, id)| User { id, name: (*n).to_string() }).collect();
        MemoryStore { users: Mutex::new(users) }
    }

    /// `n` users named `user-1` … `user-n` (ids 1..=n): production-sized state for benchmarks
    /// and profiles (`rb serve --seed-users`), where a lookup that scans every user shows up.
    pub fn generated(n: usize) -> Self {
        let users = (1..).take(n).map(|id: i64| User { id, name: format!("user-{id}") }).collect();
        MemoryStore { users: Mutex::new(users) }
    }
}

impl UserStore for MemoryStore {
    fn list(&self, after: Option<i64>, limit: usize) -> BoxFut<'_, Result<Vec<User>, StoreError>> {
        let users = lock(&self.users);
        // Ids ascend (seeded in order, `create` appends the next one), so the page starts at a
        // binary search, not a scan of every user before it.
        let start = after.map_or(0, |a| users.partition_point(|u| u.id <= a));
        let out = users.iter().skip(start).take(limit).cloned().collect();
        Box::pin(std::future::ready(Ok(out)))
    }

    fn create(&self, user: NewUser) -> BoxFut<'_, Result<User, StoreError>> {
        let mut users = lock(&self.users);
        let id = users.last().map_or(1, |u| u.id + 1);
        let u = User { id, name: user.name };
        users.push(u.clone());
        Box::pin(std::future::ready(Ok(u)))
    }

    fn ping(&self) -> BoxFut<'_, Result<(), StoreError>> {
        Box::pin(std::future::ready(Ok(())))
    }
}

/// Users in Postgres (feature `postgres`), mirroring the sqlc queries in `sql/queries/users.sql`.
#[cfg(feature = "postgres")]
pub struct PgUserStore(pub rb_db::pg::Pool);

#[cfg(feature = "postgres")]
impl PgUserStore {
    async fn client(&self) -> Result<rb_db::pg::PooledClient, StoreError> {
        self.0.get().await.map_err(|e| StoreError(e.to_string()))
    }
}

#[cfg(feature = "postgres")]
fn pg_err(e: rb_db::pg::tokio_postgres::Error) -> StoreError {
    StoreError(e.to_string())
}

#[cfg(feature = "postgres")]
impl UserStore for PgUserStore {
    fn list(&self, after: Option<i64>, limit: usize) -> BoxFut<'_, Result<Vec<User>, StoreError>> {
        Box::pin(async move {
            let c = self.client().await?;
            let stmt = c.prepare_cached("SELECT id, name FROM users WHERE id > $1 ORDER BY id LIMIT $2").await.map_err(pg_err)?;
            let limit = i64::try_from(limit).unwrap_or(i64::MAX);
            let rows = c.query(&stmt, &[&after.unwrap_or(0), &limit]).await.map_err(pg_err)?;
            Ok(rows.iter().map(|r| User { id: r.get(0), name: r.get(1) }).collect())
        })
    }

    fn create(&self, user: NewUser) -> BoxFut<'_, Result<User, StoreError>> {
        Box::pin(async move {
            let c = self.client().await?;
            let stmt = c.prepare_cached("INSERT INTO users (name) VALUES ($1) RETURNING id, name").await.map_err(pg_err)?;
            let r = c.query_one(&stmt, &[&user.name]).await.map_err(pg_err)?;
            Ok(User { id: r.get(0), name: r.get(1) })
        })
    }

    fn ping(&self) -> BoxFut<'_, Result<(), StoreError>> {
        Box::pin(async move { rb_db::pg::ping(&self.0).await.map_err(|e| StoreError(e.to_string())) })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn generated_store_has_n_users_in_id_order() {
        let s = MemoryStore::generated(1000);
        let tail = s.list(Some(997), 10).await.expect("list");
        assert_eq!(
            tail,
            vec![
                User { id: 998, name: "user-998".into() },
                User { id: 999, name: "user-999".into() },
                User { id: 1000, name: "user-1000".into() }
            ]
        );
        assert_eq!(s.create(NewUser { name: "next".into() }).await.expect("create").id, 1001);
        assert_eq!(s.list(Some(1001), 10).await.expect("past the end"), Vec::<User>::new());
        assert_eq!(s.list(Some(-5), 2).await.expect("before the start").first().map(|u| u.id), Some(1));
        assert_eq!(s.list(None, 1).await.expect("first").first().map(|u| u.id), Some(1));
        assert_eq!(MemoryStore::generated(0).list(None, 10).await.expect("list"), Vec::<User>::new());
    }
}
