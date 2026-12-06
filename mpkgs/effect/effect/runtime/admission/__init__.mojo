"""Shared provider admission, affine permits, and native drain observation."""
from .capacity import AdmissionCapacity
from .ordinary import ProviderAdmission, ProviderAdmissionReservation
from .ordinary_drain import ProviderDrain, ProviderDrainWait
from .settlement import Settlement
from .tasks import (
    AdmittedTask,
    AdmittedJob,
    admit_task,
    admit_task_with_settlement,
    admit_job,
    admit_job_with_settlement,
)
from .prepared import PreparedProviderAdmission
from .permits import (
    PreparedAdmissionPermit,
    PreparedCapacityPermit,
    PreparedDriverPermit,
)
from .drain import PreparedProviderDrain
from .errors import AdmissionError, PreparedAdmissionError

comptime AdmissionPermit = PreparedAdmissionPermit
comptime CapacityPermit = PreparedCapacityPermit
