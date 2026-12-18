#![cfg(test)]

use soroban_sdk::{testutils::{Address as _, Ledger}, Address, Env, Vec};

use crate::{WillContract, WillContractClient};

fn setup() -> (Env, WillContractClient<'static>, Address, Address) {
    let env = Env::default();
    env.mock_all_auths();
    let contract_id = env.register_contract(None, WillContract);
    let client = WillContractClient::new(&env, &contract_id);
    let owner = Address::generate(&env);
    let delegate = Address::generate(&env);
    (env, client, owner, delegate)
}

#[test]
fn test_delegate_expiry_boundary_single_checkin() {
    let (env, client, owner, delegate) = setup();
    let expiry = 1_000u64;

    client.set_delegate(&owner, &Some(delegate.clone()), &Some(expiry));

    // Valid at the exact boundary.
    env.ledger().with_mut(|l| l.timestamp = expiry);
    client.check_in(&owner);

    // Invalid strictly after the boundary.
    env.ledger().with_mut(|l| l.timestamp = expiry + 1);
    let res = client.try_check_in(&owner);
    assert!(res.is_err());
}

#[test]
fn test_delegate_expiry_boundary_batch_checkin() {
    let (env, client, owner, delegate) = setup();
    let expiry = 2_000u64;

    client.set_delegate(&owner, &Some(delegate.clone()), &Some(expiry));

    let mut owners = Vec::new(&env);
    owners.push_back(owner.clone());

    // Valid at the exact boundary.
    env.ledger().with_mut(|l| l.timestamp = expiry);
    client.batch_check_in(&owners);

    // Invalid strictly after the boundary.
    env.ledger().with_mut(|l| l.timestamp = expiry + 1);
    let res = client.try_batch_check_in(&owners);
    assert!(res.is_err());
}

#[test]
fn test_delegate_indefinite_legacy_grant() {
    let (env, client, owner, delegate) = setup();

    // No expiry provided: delegation remains valid indefinitely.
    client.set_delegate(&owner, &Some(delegate.clone()), &None);

    env.ledger().with_mut(|l| l.timestamp = u64::MAX / 2);
    client.check_in(&owner);
}
