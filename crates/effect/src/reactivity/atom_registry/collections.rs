//! Ordered native/regional collections shared by the ordinary atom graph engine.
use crate::memory::{FixedVector, MemoryError, SlotLease, SlotPool};
use std::collections::{BTreeMap, BTreeSet, btree_map, btree_set};
use std::slice;

/// Ordered map using ordinary or caller-provided regional backing.
pub enum Map<K, V> {
    /// Collection or iterator backed by ordinary ordered-map storage.
    Ordinary(BTreeMap<K, V>),
    /// Collection or iterator backed by fixed regional records.
    Regional(FixedVector<'static, (K, V)>),
}
impl<K: Ord, V> Map<K, V> {
    pub(crate) fn get(&self, key: &K) -> Option<&V> {
        match self {
            Self::Ordinary(values) => values.get(key),
            Self::Regional(values) => values
                .as_slice()
                .binary_search_by(|(stored, _)| stored.cmp(key))
                .ok()
                .and_then(|index| values.as_slice().get(index))
                .map(|(_, value)| value),
        }
    }
    pub(crate) fn get_mut(&mut self, key: &K) -> Option<&mut V> {
        match self {
            Self::Ordinary(values) => values.get_mut(key),
            Self::Regional(values) => {
                let index = values
                    .as_slice()
                    .binary_search_by(|(stored, _)| stored.cmp(key))
                    .ok()?;
                values.as_mut_slice().get_mut(index).map(|(_, value)| value)
            }
        }
    }
    pub(crate) fn contains_key(&self, key: &K) -> bool {
        self.get(key).is_some()
    }
    /// Check destination space before any graph mutation or caller callback.
    pub(crate) fn admit(&self, key: &K) -> Result<(), MemoryError> {
        match self {
            Self::Ordinary(_) => Ok(()),
            Self::Regional(values)
                if values.len() < values.capacity() || self.contains_key(key) =>
            {
                Ok(())
            }
            Self::Regional(_) => Err(MemoryError::NoSlot),
        }
    }
    pub(crate) fn insert(&mut self, key: K, value: V) -> Result<Option<V>, MemoryError> {
        match self {
            Self::Ordinary(values) => Ok(values.insert(key, value)),
            Self::Regional(values) => match values
                .as_slice()
                .binary_search_by(|(stored, _)| stored.cmp(&key))
            {
                Ok(index) => Ok(Some(std::mem::replace(
                    &mut values
                        .as_mut_slice()
                        .get_mut(index)
                        .ok_or(MemoryError::NoSlot)?
                        .1,
                    value,
                ))),
                Err(index) => {
                    if values.len() == values.capacity() {
                        return Err(MemoryError::NoSlot);
                    }
                    values.push_reserved((key, value));
                    if let Some(tail) = values.as_mut_slice().get_mut(index..)
                        && tail.len() > 1
                    {
                        tail.rotate_right(1);
                    }
                    Ok(None)
                }
            },
        }
    }
    pub(crate) fn remove(&mut self, key: &K) -> Option<V> {
        match self {
            Self::Ordinary(values) => values.remove(key),
            Self::Regional(values) => {
                let index = values
                    .as_slice()
                    .binary_search_by(|(stored, _)| stored.cmp(key))
                    .ok()?;
                values.remove_at(index).map(|(_, value)| value)
            }
        }
    }
    pub(crate) fn clear(&mut self) {
        match self {
            Self::Ordinary(values) => values.clear(),
            Self::Regional(values) => values.clear(),
        }
    }
    pub(crate) fn iter(&self) -> MapIter<'_, K, V> {
        match self {
            Self::Ordinary(values) => MapIter::Ordinary(values.iter()),
            Self::Regional(values) => MapIter::Regional(values.as_slice().iter()),
        }
    }
    pub(crate) fn keys(&self) -> impl Iterator<Item = &K> {
        self.iter().map(|(key, _)| key)
    }
}

/// Borrowing iterator over an ordinary or regional ordered map.
pub enum MapIter<'a, K, V> {
    /// Collection or iterator backed by ordinary ordered-map storage.
    Ordinary(btree_map::Iter<'a, K, V>),
    /// Collection or iterator backed by fixed regional records.
    Regional(slice::Iter<'a, (K, V)>),
}
impl<'a, K, V> Iterator for MapIter<'a, K, V> {
    type Item = (&'a K, &'a V);
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::Ordinary(values) => values.next(),
            Self::Regional(values) => values.next().map(|(key, value)| (key, value)),
        }
    }
}

pub(super) struct LeasedSet<K: 'static> {
    pub(super) values: SlotLease<'static, FixedVector<'static, K>>,
    pub(super) pool: SlotPool<'static, FixedVector<'static, K>>,
}
impl<K: 'static> Drop for LeasedSet<K> {
    fn drop(&mut self) {
        self.values.clear();
    }
}
pub(super) enum Set<K: 'static> {
    Ordinary(BTreeSet<K>),
    Regional(LeasedSet<K>),
}
impl<K: Ord + 'static> Set<K> {
    pub(super) fn pop_last(&mut self) -> Option<K> {
        match self {
            Self::Ordinary(values) => values.pop_last(),
            Self::Regional(values) => values.values.pop(),
        }
    }
    pub(super) fn try_clone(&self) -> Result<Self, MemoryError>
    where
        K: Clone,
    {
        match self {
            Self::Ordinary(values) => Ok(Self::Ordinary(values.clone())),
            Self::Regional(values) => {
                let pool = values.pool.try_clone()?;
                let mut copy = pool.checkout()?;
                for value in values.values.as_slice() {
                    copy.push(value.clone()).map_err(|_| MemoryError::NoSlot)?;
                }
                Ok(Self::Regional(LeasedSet { values: copy, pool }))
            }
        }
    }

    pub(super) fn contains(&self, key: &K) -> bool {
        match self {
            Self::Ordinary(values) => values.contains(key),
            Self::Regional(values) => values.values.as_slice().binary_search(key).is_ok(),
        }
    }
    pub(super) fn admit(&self, key: &K) -> Result<(), MemoryError> {
        match self {
            Self::Ordinary(_) => Ok(()),
            Self::Regional(values)
                if values.values.len() < values.values.capacity() || self.contains(key) =>
            {
                Ok(())
            }
            Self::Regional(_) => Err(MemoryError::NoSlot),
        }
    }
    pub(super) fn insert(&mut self, key: K) -> Result<bool, MemoryError> {
        match self {
            Self::Ordinary(values) => Ok(values.insert(key)),
            Self::Regional(values) => match values.values.as_slice().binary_search(&key) {
                Ok(_) => Ok(false),
                Err(index) => {
                    if values.values.len() == values.values.capacity() {
                        return Err(MemoryError::NoSlot);
                    }
                    values.values.push_reserved(key);
                    if let Some(tail) = values.values.as_mut_slice().get_mut(index..)
                        && tail.len() > 1
                    {
                        tail.rotate_right(1);
                    }
                    Ok(true)
                }
            },
        }
    }
    pub(super) fn remove(&mut self, key: &K) -> bool {
        match self {
            Self::Ordinary(values) => values.remove(key),
            Self::Regional(values) => values
                .values
                .as_slice()
                .binary_search(key)
                .ok()
                .and_then(|index| values.values.remove_at(index))
                .is_some(),
        }
    }
    pub(super) fn difference<'a>(&'a self, other: &'a Self) -> impl Iterator<Item = &'a K> {
        self.iter().filter(move |key| !other.contains(key))
    }
    pub(super) fn iter(&self) -> SetIter<'_, K> {
        match self {
            Self::Ordinary(values) => SetIter::Ordinary(values.iter()),
            Self::Regional(values) => SetIter::Regional(values.values.as_slice().iter()),
        }
    }
}
pub(super) enum SetIter<'a, K> {
    Ordinary(btree_set::Iter<'a, K>),
    Regional(slice::Iter<'a, K>),
}
impl<'a, K> Iterator for SetIter<'a, K> {
    type Item = &'a K;
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::Ordinary(values) => values.next(),
            Self::Regional(values) => values.next(),
        }
    }
}
pub(super) enum SetIntoIter<K: 'static> {
    Ordinary(btree_set::IntoIter<K>),
    Regional(LeasedSet<K>),
}
impl<K: 'static> Iterator for SetIntoIter<K> {
    type Item = K;
    fn next(&mut self) -> Option<Self::Item> {
        match self {
            Self::Ordinary(values) => values.next(),
            Self::Regional(values) => values.values.pop(),
        }
    }
}
impl<K: 'static> IntoIterator for Set<K> {
    type Item = K;
    type IntoIter = SetIntoIter<K>;
    fn into_iter(self) -> Self::IntoIter {
        match self {
            Self::Ordinary(values) => SetIntoIter::Ordinary(values.into_iter()),
            Self::Regional(mut values) => {
                values.values.as_mut_slice().reverse();
                SetIntoIter::Regional(values)
            }
        }
    }
}

impl<'a, K: Ord + 'static> IntoIterator for &'a Set<K> {
    type Item = &'a K;
    type IntoIter = SetIter<'a, K>;
    fn into_iter(self) -> Self::IntoIter {
        self.iter()
    }
}
