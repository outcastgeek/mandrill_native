"""Thin entry point for the modular 512 MB Effect-based ASGI 3.0 Gateway.

Usage:
  gateway [--bind 127.0.0.1:0] [--max-conns 32] [--max-reqs 16] [--workers 2] [--root-path ""]
"""

from std.sys import argv
from effect import (
    CACHE_LINE_ALIGNMENT,
    Effect,
    EffectConstruction,
    MemoryPlan,
    Partition,
    RegionAllocator,
    RegionKey,
    RunCancellation,
)
from asgi import (
    AsgiError,
    AsgiExtensions,
    AsgiHost,
    AsgiServer,
    AsgiTokioRuntime,
    asgi_wait_for_shutdown,
    run_effect_exit,
)
from gateway.budget import (
    AppDomainSegment,
    AsgiCleanupSegment,
    AsgiDriverSegment,
    AsgiPayloadSegment,
    ROOT_BUDGET_BYTES,
    RUST_SEGMENT_BYTES,
    RustServerSegment,
    build_host_capacities,
    build_tokio_config,
    build_validated_rust_budget,
    verify_gateway_comptime_proofs,
)
from gateway.env import GatewayEnv, GatewayServices, GatewayState
from gateway.policy import build_gateway_policy, on_mem
from gateway.routes import gateway_dispatch, gateway_fast_sync


def _announce_ready_and_wait(
    host: AsgiHost, c: EffectConstruction[AsgiError, GatewayEnv]
) -> Effect[NoneType, AsgiError, GatewayEnv]:
    print("READY " + host.address().address_string(), flush=True)
    return asgi_wait_for_shutdown[AsgiError, GatewayEnv](c)


def _parse_uint32(s: String, fallback: UInt32) -> UInt32:
    try:
        var v = Int(s)
        if v > 0:
            return UInt32(v)
    except:
        pass
    return fallback


def main() raises:
    verify_gateway_comptime_proofs[GatewayEnv]()

    var bind_addr = String("127.0.0.1:8080")
    var root_path = String("")
    var max_conns = UInt32(32)
    var max_reqs = UInt32(16)
    var workers = UInt32(2)
    var args = argv()
    var idx = 1
    while idx < len(args):
        var a = String(args[idx])
        if a == "--bind" and idx + 1 < len(args):
            bind_addr = String(args[idx + 1])
            idx += 2
        elif a == "--root-path" and idx + 1 < len(args):
            root_path = String(args[idx + 1])
            idx += 2
        elif a == "--max-conns" and idx + 1 < len(args):
            max_conns = _parse_uint32(String(args[idx + 1]), max_conns)
            idx += 2
        elif a == "--max-reqs" and idx + 1 < len(args):
            max_reqs = _parse_uint32(String(args[idx + 1]), max_reqs)
            idx += 2
        elif a == "--workers" and idx + 1 < len(args):
            workers = _parse_uint32(String(args[idx + 1]), workers)
            idx += 2
        else:
            idx += 1

    var tokio_cfg = build_tokio_config(workers)
    var cap = build_host_capacities(max_conns, max_reqs)
    var rust_budget = build_validated_rust_budget(tokio_cfg, cap)

    # Consumer carves ONE 512 MB root MemoryPlan into physically disjoint dedicated segments.
    var plan = MemoryPlan(ROOT_BUDGET_BYTES, alignment=rust_budget.alignment)
    var rust_reg = plan.partition(
        Partition[RustServerSegment](
            1, RUST_SEGMENT_BYTES, alignment=rust_budget.alignment
        )
    )
    var driver_reg = plan.partition(
        Partition[AsgiDriverSegment](8192, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var payload_reg = plan.partition(
        Partition[AsgiPayloadSegment](
            16384, 4096, alignment=CACHE_LINE_ALIGNMENT
        )
    )
    var cleanup_reg = plan.partition(
        Partition[AsgiCleanupSegment](
            4096, 4096, alignment=CACHE_LINE_ALIGNMENT
        )
    )
    var app_reg = plan.partition(
        Partition[AppDomainSegment](1024, 4096, alignment=CACHE_LINE_ALIGNMENT)
    )
    var sealed = plan^.seal()

    var rust_mem = rust_reg.select(RegionKey[RustServerSegment]()).try_clone()
    var driver_mem = driver_reg.select(
        RegionKey[AsgiDriverSegment]()
    ).try_clone()
    var payload_mem = payload_reg.select(
        RegionKey[AsgiPayloadSegment]()
    ).try_clone()
    var cleanup_mem = cleanup_reg.select(
        RegionKey[AsgiCleanupSegment]()
    ).try_clone()
    var app_mem = app_reg.select(RegionKey[AppDomainSegment]()).try_clone()

    var rust_alloc = RegionAllocator(rust_mem)
    var payload_alloc = RegionAllocator(payload_mem)
    var rt = AsgiTokioRuntime.prepare(
        rust_alloc, driver_mem, rust_budget, tokio_cfg
    )
    var state = (
        app_mem.reserve[GatewayState]().initialize(GatewayState()).share()
    )
    var cancel = RunCancellation.prepare(driver_mem)

    var exts = AsgiExtensions.create(driver_mem)
    exts.add_demo_header_tag(UInt64(777), "x-asgi-gateway-ext", "mojo-effect")

    var c = EffectConstruction[AsgiError, GatewayEnv](
        driver_mem.try_clone(), on_mem
    )
    var app = (
        Effect[NoneType, AsgiError, GatewayEnv]
        .succeed[on_mem](NoneType(), c.memory())
        .flat_map_with_storage[Int, NoneType, gateway_dispatch](c, 0)
    )
    var server = (
        AsgiServer[AsgiError, GatewayEnv](
            bind_addr, cap, build_gateway_policy(), app^
        )
        .with_extensions(exts^)
        .with_root_path(root_path)
        .with_fast_sync[gateway_fast_sync]()
    )
    var prog = server^.with_host[NoneType, _announce_ready_and_wait, on_mem](c)

    var services_slot = (
        app_mem.reserve[GatewayServices]()
        .initialize(
            GatewayServices(
                driver_mem.try_clone(),
                payload_mem.try_clone(),
                cleanup_mem.try_clone(),
                rust_alloc^,
                payload_alloc^,
                rt^,
                state.try_clone(),
            )
        )
        .share()
    )
    var env = GatewayEnv(services_slot^, cancel^, None)

    var exit = run_effect_exit(prog^, env^)
    var started_cnt = Int(state.value().started.load())
    var stopped_cnt = Int(state.value().stopped.load())
    var served_cnt = Int(state.value().requests_served.load())
    _ = state^
    _ = exit^

    print(
        "SHUTDOWN_OK started="
        + String(started_cnt)
        + " stopped="
        + String(stopped_cnt)
        + " served="
        + String(served_cnt)
        + " rust_active="
        + String(rust_mem.usage().active)
        + " driver_active="
        + String(driver_mem.usage().active)
        + " payload_active="
        + String(payload_mem.usage().active)
        + " cleanup_active="
        + String(cleanup_mem.usage().active),
        flush=True,
    )
    _ = sealed^
