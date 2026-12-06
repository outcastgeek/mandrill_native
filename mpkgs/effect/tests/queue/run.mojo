from runtime import main as fifo
from direct import main as direct
from lifecycle import main as lifecycle
from shutdown import main as shutdown
from withdrawal import main as withdrawal
from factory import main as factory
from effect_consumer import main as effect_consumer
from pending_effect import main as pending_effect
from reasons import main as reasons
from policies import main as policies
from policy_effects import main as policy_effects
from captured import main as captured
from captured_refusal import main as captured_refusal
from captured_effect import main as captured_effect
from captured_pending_effect import main as captured_pending_effect
from capture_owned_consumer import main as capture_owned_consumer
from capture_effect_owned_consumer import main as capture_effect_owned_consumer


def main() raises:
    fifo()
    direct()
    lifecycle()
    shutdown()
    withdrawal()
    factory()
    effect_consumer()
    pending_effect()
    reasons()
    policies()
    policy_effects()
    captured()
    captured_refusal()
    captured_effect()
    captured_pending_effect()
    capture_owned_consumer()
    capture_effect_owned_consumer()
