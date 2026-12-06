"""Aggregate source consumer for the current PubSub reconciliation."""
from run import main as existing_pub_sub
from ordinary import main as ordinary
from prepared_capacity import main as prepared_capacity
from subscription import main as subscription
from callback import main as callback
from publication_admission import main as publication_admission
from payload_owner import main as payload_owner
from subscription_native import main as subscription_native


def main() raises:
    existing_pub_sub()
    ordinary()
    prepared_capacity()
    subscription()
    callback()
    publication_admission()
    payload_owner()
    subscription_native()
