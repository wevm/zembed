"""The `_uuid` module, as CPython builds it without libuuid.

The sandbox has no hardware address and no system UUID generator, so `uuid` derives time-based
UUIDs from its own clock and random node.
"""

has_uuid_generate_time_safe = 0
has_stable_extractable_node = 0
