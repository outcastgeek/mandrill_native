//! Declared SQL type names and storage affinities used by Turso value decoders.

use std::{fmt, sync::Arc};

use sqlx_core::type_info::TypeInfo;

/// `SQLite`-compatible Turso type information
#[derive(Clone)]
pub struct TursoTypeInfo {
    /// Type name retained as static, shared dynamic, or prepared regional storage.
    name: TypeName,
}

#[derive(Clone)]
/// Type name ownership chosen between static common names, shared dynamic names, and regional spans.
enum TypeName {
    /// Use a known SQL type name without acquiring an owner.
    Static(
        /// The static SQL type name.
        &'static str,
    ),
    /// Share ownership of an ordinary dynamic SQL type name.
    Shared(
        /// The retained string containing the SQL type name.
        Arc<str>,
    ),
    /// Read a type name from the admitted regional metadata.
    Regional(
        /// The name retaining its immutable regional bytes.
        crate::prepared_rows::metadata::ColumnName,
    ),
}

impl TypeName {
    /// Borrow the name through its retained storage representation.
    fn as_str(&self) -> &str {
        match self {
            Self::Static(name) => name,
            Self::Shared(name) => name,
            Self::Regional(name) => name.as_str(),
        }
    }
}

impl fmt::Debug for TursoTypeInfo {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("TursoTypeInfo")
            .field("name", &self.name())
            .finish()
    }
}

impl PartialEq for TursoTypeInfo {
    fn eq(&self, other: &Self) -> bool {
        self.name() == other.name()
    }
}

impl Eq for TursoTypeInfo {}

#[cfg(feature = "offline")]
impl serde::Serialize for TursoTypeInfo {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        use serde::ser::SerializeStruct;
        let mut state = serializer.serialize_struct("TursoTypeInfo", 1)?;
        state.serialize_field("name", self.name())?;
        state.end()
    }
}

#[cfg(feature = "offline")]
impl<'de> serde::Deserialize<'de> for TursoTypeInfo {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(serde::Deserialize)]
        #[serde(rename = "TursoTypeInfo")]
        struct Fields<'a> {
            #[serde(borrow)]
            /// Type name retained as static, shared dynamic, or prepared regional storage.
            name: std::borrow::Cow<'a, str>,
        }
        let fields = Fields::deserialize(deserializer)?;
        Ok(Self::from_borrowed_name(&fields.name))
    }
}

impl TursoTypeInfo {
    /// `NULL` storage class
    pub const NULL: Self = Self {
        name: TypeName::Static("NULL"),
    };

    /// Creates a type info value from a static type name
    #[must_use]
    pub const fn new(name: &'static str) -> Self {
        Self {
            name: TypeName::Static(name),
        }
    }

    /// Creates a type info value from a dynamic type name
    pub fn from_name(name: impl Into<String>) -> Self {
        Self::from_borrowed_name(&name.into())
    }

    /// Retain type-name ownership fallibly when it references prepared metadata.
    pub(crate) fn try_clone_prepared(&self) -> Result<Self, crate::PreparedTursoRowMemoryError> {
        Ok(Self {
            name: match &self.name {
                TypeName::Static(name) => TypeName::Static(name),
                TypeName::Shared(name) => TypeName::Shared(Arc::clone(name)),
                TypeName::Regional(name) => TypeName::Regional(name.try_clone_prepared()?),
            },
        })
    }

    /// Return a static slice for common exact-case `SQLite`/Turso declared type names.
    pub(crate) fn static_name(name: &str) -> Option<&'static str> {
        match name {
            "NULL" => Some("NULL"),
            "INT" => Some("INT"),
            "INTEGER" => Some("INTEGER"),
            "BIGINT" => Some("BIGINT"),
            "SMALLINT" => Some("SMALLINT"),
            "TINYINT" => Some("TINYINT"),
            "REAL" => Some("REAL"),
            "FLOAT" => Some("FLOAT"),
            "DOUBLE" => Some("DOUBLE"),
            "DOUBLE PRECISION" => Some("DOUBLE PRECISION"),
            "TEXT" => Some("TEXT"),
            "BLOB" => Some("BLOB"),
            "NUMERIC" => Some("NUMERIC"),
            "DECIMAL" => Some("DECIMAL"),
            "BOOLEAN" => Some("BOOLEAN"),
            "BOOL" => Some("BOOL"),
            "DATE" => Some("DATE"),
            "TIME" => Some("TIME"),
            "DATETIME" => Some("DATETIME"),
            "TIMESTAMP" => Some("TIMESTAMP"),
            "ANY" => Some("ANY"),
            _ => None,
        }
    }

    /// Intern common storage classes as static names and retain other names in shared storage.
    pub(crate) fn from_borrowed_name(name: &str) -> Self {
        Self {
            name: Self::static_name(name)
                .map_or_else(|| TypeName::Shared(Arc::from(name)), TypeName::Static),
        }
    }

    /// Retain a captured declared type directly in its prepared metadata backing.
    pub(crate) const fn from_prepared(name: crate::prepared_rows::metadata::ColumnName) -> Self {
        Self {
            name: TypeName::Regional(name),
        }
    }

    /// Search declared type bytes case-insensitively without allocating a normalized copy.
    fn contains_ascii(&self, needle: &str) -> bool {
        self.name()
            .as_bytes()
            .windows(needle.len())
            .any(|part| part.eq_ignore_ascii_case(needle.as_bytes()))
    }

    /// Recognize `SQLite` integer affinity by an ASCII-insensitive INT substring.
    pub(crate) fn has_integer_affinity(&self) -> bool {
        self.contains_ascii("int")
    }

    /// Recognize the adapter's exact BOOL and BOOLEAN declared type aliases.
    pub(crate) fn has_bool_affinity(&self) -> bool {
        self.name().eq_ignore_ascii_case("boolean") || self.name().eq_ignore_ascii_case("bool")
    }

    /// Recognize CHAR, CLOB, or `TEXT` substrings for string decode compatibility.
    pub(crate) fn has_text_affinity(&self) -> bool {
        self.contains_ascii("char") || self.contains_ascii("clob") || self.contains_ascii("text")
    }

    /// Recognize the exact `BLOB` declaration used for binary decode compatibility.
    pub(crate) fn has_blob_affinity(&self) -> bool {
        self.name().eq_ignore_ascii_case("blob")
    }

    /// Recognize `REAL`, FLOAT, and DOUBLE substrings for floating-point decode compatibility.
    pub(crate) fn has_real_affinity(&self) -> bool {
        self.contains_ascii("real") || self.contains_ascii("floa") || self.contains_ascii("doub")
    }

    /// Recognize NUMERIC and DECIMAL declarations for decimal decode compatibility.
    pub(crate) fn has_numeric_affinity(&self) -> bool {
        self.contains_ascii("numeric") || self.contains_ascii("decimal")
    }

    #[cfg(any(feature = "chrono", feature = "time"))]
    /// Recognize the exact DATE declaration for optional temporal decoders.
    pub(crate) fn has_date_affinity(&self) -> bool {
        self.name().eq_ignore_ascii_case("date")
    }

    #[cfg(any(feature = "chrono", feature = "time"))]
    /// Recognize the exact TIME declaration for optional temporal decoders.
    pub(crate) fn has_time_affinity(&self) -> bool {
        self.name().eq_ignore_ascii_case("time")
    }

    #[cfg(any(feature = "chrono", feature = "time"))]
    /// Recognize DATETIME and TIMESTAMP declarations for optional temporal decoders.
    pub(crate) fn has_datetime_affinity(&self) -> bool {
        self.name().eq_ignore_ascii_case("datetime")
            || self.name().eq_ignore_ascii_case("timestamp")
    }
}

impl TypeInfo for TursoTypeInfo {
    fn is_null(&self) -> bool {
        self.name() == "NULL"
    }

    fn name(&self) -> &str {
        self.name.as_str()
    }
}

impl fmt::Display for TursoTypeInfo {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(self.name())
    }
}

impl Default for TursoTypeInfo {
    fn default() -> Self {
        Self::NULL
    }
}
