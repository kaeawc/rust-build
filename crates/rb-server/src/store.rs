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

    /// `n` synthetic users (`user-0000001`, …, ids 1..=n): production-sized state for benchmarks and
    /// profiling (`rb serve --seed-users`), so a lookup that is O(inventory) shows up before
    /// production finds it.
    pub fn synthetic(n: usize) -> Self {
        let users = (1..).take(n).map(|id: i64| User { id, name: format!("user-{id:07}") }).collect();
        MemoryStore { users: Mutex::new(users) }
    }
}

impl UserStore for MemoryStore {
    fn list(&self, after: Option<i64>, limit: usize) -> BoxFut<'_, Result<Vec<User>, StoreError>> {
        let users = lock(&self.users);
        // Ids ascend (`create` appends the next one), so the page starts at a binary search, not a
        // scan: a deep page of 100k users was 60% of a call's CPU (docs/benchmarks.md, P1–P2).
        let start = after.map_or(0, |a| users.partition_point(|u| u.id <= a));
        let out = users.get(start..).unwrap_or_default().iter().take(limit).cloned().collect();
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
    async fn synthetic_store_holds_n_users_with_ascending_ids() {
        let store = MemoryStore::synthetic(1_000);
        let all = store.list(None, usize::MAX).await.expect("list");
        assert_eq!(all.len(), 1_000);
        assert_eq!(all.first(), Some(&User { id: 1, name: "user-0000001".into() }));
        assert_eq!(all.last(), Some(&User { id: 1_000, name: "user-0001000".into() }));
        let tail = store.list(Some(998), 10).await.expect("list");
        assert_eq!(tail.iter().map(|u| u.id).collect::<Vec<_>>(), [999, 1_000]);
        assert_eq!(store.create(NewUser { name: "next".into() }).await.expect("create").id, 1_001);
    }

    /// `list` binary-searches the cursor: same pages as a filter over every user, for cursors
    /// before, inside, between and past the ids.
    #[tokio::test]
    async fn list_after_matches_a_full_scan() {
        let store = MemoryStore::seeded(&["a", "b", "c", "d", "e"]);
        let all = store.list(None, usize::MAX).await.expect("list");
        for after in [None, Some(i64::MIN), Some(-1), Some(0), Some(1), Some(3), Some(4), Some(5), Some(6), Some(i64::MAX)] {
            for limit in [0, 1, 2, 10] {
                let want: Vec<User> = all.iter().filter(|u| after.is_none_or(|a| u.id > a)).take(limit).cloned().collect();
                assert_eq!(store.list(after, limit).await.expect("list"), want, "after {after:?}, limit {limit}");
            }
        }
    }
}
