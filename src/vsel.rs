//! How many rows `column ==> query` keeps, for the planner: the operators' RESTRICT function.
//!
//! Up to 0.6.0 Postgres took every such query for one row in 1,000 (`contsel`), whatever its radius, and
//! with that guess it weighed the index against a table scan, a text index or an order by another column.
//! Here the index says: the query is asked of a sample of its rows, spread evenly over its lists (so each
//! part of the space has its share of the sample), by the search that answers it in a scan. The sample is
//! read where the cache is mapped, never from the table. Where that cannot be done (the query is not known
//! while planning, no calipers index on the column, no cache on this node, a table with row security, whose
//! hidden rows the estimate would count) the old guess stands.

use crate::vquery::{Node, Query};
use calipers::{Scratch, Tolerance};
use pgrx::prelude::*;
use std::cell::RefCell;
use std::collections::HashSet;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::time::{Duration, Instant};

/// The guess where nothing is known: what `contsel` gives.
const UNKNOWN: f64 = 0.001;
/// The rows asked first, and, where fewer than `FEW` of them match, next: one row in `STRIDE`, if that is more
/// and up to `NEXT`. (2,048 rows of 768 dimensions take about 0.4 ms, 16,384 some 2.5. The larger sample
/// only tells rare from rarer, which matters more the larger the table is.)
const FIRST: usize = 2048;
const NEXT: usize = 16_384;
const STRIDE: usize = 100;
const FEW: usize = 8;
const WARM: Duration = Duration::from_millis(5);
/// The most names a query may have to be asked of a sample; past `SHARED` they share one sample's work.
const NAMES: usize = 256;
const SHARED: usize = 8;
/// The estimates a backend remembers (a plan asks for each several times, and a prepared statement's
/// custom plans ask again).
const KEPT: usize = 32;

/// An index and its build, and the operator and the query's bytes, hashed.
type Asked = (u32, u64, u64);

thread_local! {
    static LATELY: RefCell<Vec<(Asked, f64)>> = const { RefCell::new(Vec::new()) };
}

#[pg_extern(sql = false)]
fn calipers_vquery_sel(fcinfo: pg_sys::FunctionCallInfo) -> f64 {
    // SAFETY: called by the planner (the SQL declares it STRICT, and `internal` arguments keep others from
    // calling it) with its PlannerInfo, the operator, the operands and the relation, or 0 for any.
    unsafe {
        let args = (*fcinfo).args.as_slice(4);
        let (root, operands, relid) = (args[0].value.cast_mut_ptr::<pg_sys::PlannerInfo>(), args[2].value.cast_mut_ptr::<pg_sys::List>(), args[3].value.value() as i32);
        let operator = pg_sys::Oid::from(args[1].value.value() as u32);
        let mut var = pg_sys::VariableStatData::default();
        let (mut other, mut left) = (std::ptr::null_mut(), false);
        if !pg_sys::get_restriction_variable(root, operands, relid, &mut var, &mut other, &mut left) {
            return UNKNOWN;
        }
        let share = share(root, operator, &var, other);
        if let (false, Some(free)) = (var.statsTuple.is_null(), var.freefunc) {
            free(var.statsTuple);
        }
        share.unwrap_or(UNKNOWN).clamp(0.0, 1.0)
    }
}

/// The share of the relation's rows that match, or `None` where it cannot be told.
unsafe fn share(root: *mut pg_sys::PlannerInfo, operator: pg_sys::Oid, var: &pg_sys::VariableStatData, query: *mut pg_sys::Node) -> Option<f64> {
    // SAFETY: the planner's structures for the query it plans; it holds the locks of its tables and their
    // indexes, and the datum of a constant lives as long as the plan's memory.
    unsafe {
        if var.rel.is_null() || query.is_null() || (*query).type_ != pg_sys::NodeTag::T_Const || (*root).qual_security_level > 0 {
            return None;
        }
        let query = query.cast::<pg_sys::Const>();
        if (*query).constisnull {
            return Some(0.0); // (the operators are strict)
        }
        let handler = pg_sys::get_index_am_oid(c"calipers".as_ptr(), true);
        let index = pgrx::PgList::<pg_sys::IndexOptInfo>::from_pg((*var.rel).indexlist).iter_ptr().find(|&i| {
            (*i).relam == handler
                && !(*i).hypothetical
                && ((*i).indpred.is_null() || (*i).predOK)
                && pg_sys::get_op_opfamily_strategy(operator, *(*i).opfamily) != 0
                && pg_sys::match_index_to_operand(var.var, 0, i)
        })?;
        let nulls = if var.statsTuple.is_null() { 0.0 } else { (*pg_sys::GETSTRUCT!(var.statsTuple).get().cast::<pg_sys::FormData_pg_statistic>()).stanullfrac as f64 };
        let sets = pg_sys::get_element_type(var.vartype) != pg_sys::InvalidOid;
        let rel = pg_sys::index_open((*index).indexoid, pg_sys::NoLock as pg_sys::LOCKMODE);
        let share = asked_of(rel, operator, (*query).constvalue, sets, (*var.rel).tuples * (1.0 - nulls));
        pg_sys::index_close(rel, pg_sys::NoLock as pg_sys::LOCKMODE);
        Some(share? * (1.0 - nulls))
    }
}

/// The share of the rows with a vector (`rows` of them, by the planner's count) that match `query`, by the index.
unsafe fn asked_of(index: pg_sys::Relation, operator: pg_sys::Oid, query: pg_sys::Datum, sets: bool, rows: f64) -> Option<f64> {
    // SAFETY: an open index of ours, and a datum of the operator's right type.
    unsafe {
        if (*(*index).rd_rel).relkind != pg_sys::RELKIND_INDEX as std::ffi::c_char {
            return None; // (a partitioned table's index has no pages: each partition's is asked for its own rows)
        }
        let mut meta = crate::store::read_meta(index);
        if meta.bytes == 0 {
            return None; // (an index with no segment holds its rows as vectors, in the order they came)
        }
        let datum = pg_sys::pg_detoast_datum(query.cast_mut_ptr());
        let mut hash = DefaultHasher::new();
        (operator.to_u32(), sets, pgrx::varlena::varlena_to_byte_slice(datum)).hash(&mut hash);
        let key = ((*index).rd_id.to_u32(), meta.generation, hash.finish());
        if let Some(share) = LATELY.with_borrow(|l| l.iter().find(|(k, _)| *k == key).map(|(_, s)| *s)) {
            return Some(share);
        }
        // (the cache this backend has mapped, of whatever fold, or one on this node: none is made here)
        let mapped = crate::store::mapped_lately(index).or_else(|| if meta.v5() { crate::store::once::find(index, &mut meta, crate::store::once::Find::Named) } else { crate::store::mapped_if_there(index, &meta) })?;
        let query = crate::vquery::read(pg_sys::Datum::from(datum), meta.metric());
        if query.vectors.is_empty() || query.vectors.len() > NAMES || query.vectors.iter().any(|v| v.len() != meta.dim as usize) {
            return None;
        }
        let n = mapped.seg.rows();
        // (an index of sets has an entry for each vector of a row's set)
        let each = if sets { n as f64 / rows.max(1.0) } else { 1.0 };
        let sample = |want: usize| of_sample(&mapped.seg, &query, (want * SHARED / query.vectors.len().max(SHARED)).min(n), sets, each);
        let start = Instant::now();
        let (matched, mut share) = sample(FIRST)?;
        let next = (n / STRIDE).min(NEXT);
        // (a first sample read from a cold disk takes a page's read a row: not eight times that. The rows asked
        // are the same for every query, so the next one finds them in memory.)
        if matched < FEW && next > FIRST && start.elapsed() < WARM {
            share = sample(next)?.1;
        }
        // (a read of damaged bytes: the scan that meets them says so and makes the cache again)
        if mapped.read_failed().is_some() {
            return None;
        }
        LATELY.with_borrow_mut(|l| {
            l.truncate(KEPT - 1);
            l.insert(0, (key, share));
        });
        Some(share)
    }
}

/// How many of `want` entries, evenly spread over the segment, match `query` (for sets: hold its rarest name),
/// and the share of rows that makes; `None` if the search read damaged bytes.
fn of_sample(seg: &calipers::Segment, query: &Query, want: usize, sets: bool, each: f64) -> Option<(usize, f64)> {
    let n = seg.rows();
    let mut bits = vec![0u64; n.div_ceil(64)];
    // (the middle of each of `want` equal stretches; n * want is far below 2^64)
    (0..want).map(|i| (2 * i + 1) * n / (2 * want)).for_each(|r| bits[r / 64] |= 1 << (r % 64));
    let mut scratch = Scratch::default();
    let tol = Tolerance { relative: 1e-9, absolute: 1e-12 };
    let mut found: Vec<HashSet<u64>> = Vec::with_capacity(query.vectors.len());
    for v in &query.vectors {
        let hits = seg.within(v, query.r2, tol, Some(&bits), &mut scratch);
        if scratch.damage().is_some() {
            return None;
        }
        found.push(hits.iter().filter(|h| (h.lower + h.upper) / 2.0 <= query.r2).map(|h| h.id).collect());
        pgrx::check_for_interrupts();
    }
    // (none of the sample: half a row of it)
    let part = |count: usize| (count as f64).max(0.5) / want as f64;
    if sets {
        // A row's vectors are not all in the sample: each name by itself, taken as independent of the others.
        let names: Vec<f64> = found.iter().map(|f| (part(f.len()) * each).min(1.0)).collect();
        return Some((found.iter().map(HashSet::len).min().unwrap_or(0), share_of(&query.root, &names)));
    }
    let all: HashSet<u64> = found.iter().flatten().copied().collect();
    let matched = all.iter().filter(|id| query.root.matches(&|t| found[t].contains(id))).count();
    Some((matched, part(matched)))
}

/// The share of rows a query keeps, given each name's.
fn share_of(node: &Node, names: &[f64]) -> f64 {
    let none = |parts: &[Node]| parts.iter().map(|p| 1.0 - share_of(p, names)).product::<f64>();
    match node {
        Node::Term(t) => names[*t],
        Node::All(parts) => parts.iter().map(|p| share_of(p, names)).product(),
        Node::Any(parts) => 1.0 - none(parts),
        Node::Without(a, b) => share_of(a, names) * (1.0 - share_of(b, names)),
        Node::AtLeast(n, parts) => {
            // (`have[k]`: the chance that k of the parts so far hold, and in the last place that n or more do)
            let mut have = vec![0.0; n + 1];
            have[0] = 1.0;
            for p in parts.iter().map(|p| share_of(p, names)) {
                for k in (0..=*n).rev() {
                    let below = if k > 0 { have[k - 1] * p } else { 0.0 };
                    have[k] = below + if k == *n { have[k] } else { have[k] * (1.0 - p) };
                }
            }
            have[*n]
        }
    }
}
