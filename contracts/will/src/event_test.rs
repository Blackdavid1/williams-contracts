#![cfg(test)]

//! Unit test for the extended `will_created` event payload.
//!
//! Previously `will_created` published only `beneficiaries_count`, so an
//! off-chain indexer building an activity feed purely from events (rather
//! than always falling back to `get_will`) could not reconstruct who a
//! will's beneficiaries actually are. The event now publishes the full
//! beneficiary list (address + allocation pairs), bounded by
//! `MAX_BENEFICIARIES` — see the doc comment on `events::will_created` for
//! the payload-size tradeoff.
//!
//! Self-contained module (its own `setup`) so it does not depend on the
//! large pre-existing `test.rs` suite, which still constructs `Beneficiary`
//! via the old `basis_points` field.

use soroban_sdk::{
    symbol_short,
    testutils::{Address as _, Ledger},
    token::StellarAssetClient,
    vec, Address, Env, IntoVal,
};

use crate::event_test_support as ev;
use crate::{Allocation, Beneficiary, WillContract, WillContractClient};

/// The ledger timestamp both tests fix the environment to; `create_will`'s
/// `created` event publishes the first check-in deadline off this clock, so
/// the expected event is built from the same constant rather than a
/// hard-coded duplicate.
const CREATED_AT: u64 = 1_700_000_000;

/// The deadline `create_will` publishes for a `checkin_period_days`-day
/// period set at [`CREATED_AT`].
fn expected_deadline(checkin_period_days: u64) -> u64 {
    CREATED_AT + checkin_period_days * 86_400
}

#[test]
fn will_created_event_includes_full_beneficiary_list() {
    let env = Env::default();
    env.mock_all_auths();
    env.ledger().set_timestamp(1_700_000_000);

    let owner = Address::generate(&env);
    let sac = env.register_stellar_asset_contract_v2(owner.clone());
    let token_address = sac.address();
    StellarAssetClient::new(&env, &token_address).mint(&owner, &1_000_000_000);

    let contract_id = env.register(WillContract, ());
    let client = WillContractClient::new(&env, &contract_id);

    let beneficiary_a = Address::generate(&env);
    let beneficiary_b = Address::generate(&env);
    let beneficiaries = vec![
        &env,
        Beneficiary {
            address: beneficiary_a.clone(),
            allocation: Allocation::Percentage(7_000),
        },
        Beneficiary {
            address: beneficiary_b.clone(),
            allocation: Allocation::Percentage(3_000),
        },
    ];
    let tokens = vec![&env, (token_address, 1_000_000_i128)];

    let will_id = client.create_will(
        &owner,
        &tokens,
        &beneficiaries,
        &90,
        &7,
        &vec![&env],
        &0,
        &None,
        &0,
    );

    let event = ev::find_event(
        &env,
        symbol_short!("created"),
        Some(will_id),
        "will_created",
    );
    let expected = ev::expected_event(
        &env,
        &contract_id,
        ev::topics(&env, symbol_short!("created"), &[will_id]),
        (
            owner.clone(),
            1u32,
            beneficiaries.clone(),
            expected_deadline(90),
        )
            .into_val(&env),
    );
    assert_eq!(
        event, expected,
        "will_created payload must match what create_will was given"
    );
}

/// Verify that `will_created` event is correctly emitted when guardians are
/// specified at will creation time, and the event includes the full beneficiary list.
#[test]
fn will_created_event_with_guardians_included() {
    let env = Env::default();
    env.mock_all_auths();
    env.ledger().set_timestamp(1_700_000_000);

    let owner = Address::generate(&env);
    let sac = env.register_stellar_asset_contract_v2(owner.clone());
    let token_address = sac.address();
    StellarAssetClient::new(&env, &token_address).mint(&owner, &1_000_000_000);

    let contract_id = env.register(WillContract, ());
    let client = WillContractClient::new(&env, &contract_id);

    let beneficiary_a = Address::generate(&env);
    let beneficiary_b = Address::generate(&env);
    let guardian_1 = Address::generate(&env);
    let guardian_2 = Address::generate(&env);

    let beneficiaries = vec![
        &env,
        Beneficiary {
            address: beneficiary_a.clone(),
            allocation: Allocation::Percentage(6_000),
        },
        Beneficiary {
            address: beneficiary_b.clone(),
            allocation: Allocation::Percentage(4_000),
        },
    ];
    let tokens = vec![&env, (token_address, 1_000_000_i128)];
    let guardians = vec![&env, guardian_1.clone(), guardian_2.clone()];

    let will_id = client.create_will(
        &owner,
        &tokens,
        &beneficiaries,
        &90,
        &7,
        &guardians,
        &2,
        &None,
        &0,
    );

    let event = ev::find_event(
        &env,
        symbol_short!("created"),
        Some(will_id),
        "will_created",
    );
    let expected = ev::expected_event(
        &env,
        &contract_id,
        ev::topics(&env, symbol_short!("created"), &[will_id]),
        (
            owner.clone(),
            1u32,
            beneficiaries.clone(),
            expected_deadline(90),
        )
            .into_val(&env),
    );
    assert_eq!(
        event, expected,
        "will_created must carry the beneficiary list even when guardians are set"
    );
}

/// Verify that `will_split` publishes a bounded per-token receipt whose
/// entries match the token balances actually credited to each child.
#[test]
fn will_split_event_includes_per_token_child_allocations() {
    let env = Env::default();
    env.mock_all_auths();
    env.ledger().set_timestamp(CREATED_AT);

    let owner = Address::generate(&env);
    let sac_a = env.register_stellar_asset_contract_v2(owner.clone());
    let token_a = sac_a.address();
    StellarAssetClient::new(&env, &token_a).mint(&owner, &1_000_000_000);

    let sac_b = env.register_stellar_asset_contract_v2(owner.clone());
    let token_b = sac_b.address();
    StellarAssetClient::new(&env, &token_b).mint(&owner, &1_000_000_000);

    let contract_id = env.register(WillContract, ());
    let client = WillContractClient::new(&env, &contract_id);

    let child_a = Address::generate(&env);
    let child_b = Address::generate(&env);
    let beneficiaries = vec![
        &env,
        Beneficiary {
            address: child_a.clone(),
            allocation: Allocation::Percentage(6_000),
        },
        Beneficiary {
            address: child_b.clone(),
            allocation: Allocation::Percentage(4_000),
        },
    ];
    let tokens = vec![&env, (token_a.clone(), 1_000_000_i128), (token_b.clone(), 500_000_i128)];

    let will_id = client.create_will(
        &owner,
        &tokens,
        &beneficiaries,
        &90,
        &7,
        &vec![&env],
        &0,
        &None,
        &0,
    );

    client.trigger_will(&will_id);

    let event = ev::find_event(
        &env,
        symbol_short!("split"),
        Some(will_id),
        "will_split",
    );

    let expected_allocations = vec![
        &env,
        (child_a.clone(), token_a.clone(), 600_000_i128),
        (child_a.clone(), token_b.clone(), 300_000_i128),
        (child_b.clone(), token_a.clone(), 400_000_i128),
        (child_b.clone(), token_b.clone(), 200_000_i128),
    ];

    let expected = ev::expected_event(
        &env,
        &contract_id,
        ev::topics(&env, symbol_short!("split"), &[will_id]),
        (will_id, expected_allocations.clone()).into_val(&env),
    );
    assert_eq!(
        event, expected,
        "will_split receipt must publish every child token allocation"
    );

    let token_a_client = soroban_sdk::token::TokenClient::new(&env, &token_a);
    let token_b_client = soroban_sdk::token::TokenClient::new(&env, &token_b);
    for (child, token, amount) in expected_allocations.iter() {
        let balance = if token == token_a {
            token_a_client.balance(child)
        } else {
            token_b_client.balance(child)
        };
        assert_eq

/// Verify that `check_in` events distinguish the authenticated actor from the
/// estate owner, covering both the owner path and the delegate path.
#[test]
fn check_in_event_distinguishes_actor_and_owner() {
    let env = Env::default();
    env.mock_all_auths();
    env.ledger().set_timestamp(CREATED_AT);

    let owner = Address::generate(&env);
    let delegate = Address::generate(&env);
    let sac = env.register_stellar_asset_contract_v2(owner.clone());
    let token_address = sac.address();
    StellarAssetClient::new(&env, &token_address).mint(&owner, &1_000_000_000);

    let contract_id = env.register(WillContract, ());
    let client = WillContractClient::new(&env, &contract_id);

    let beneficiary = Address::generate(&env);
    let beneficiaries = vec![
        &env,
        Beneficiary {
            address: beneficiary.clone(),
            allocation: Allocation::Percentage(10_000),
        },
    ];
    let tokens = vec![&env, (token_address, 1_000_000_i128)];

    let will_id = client.create_will(
        &owner,
        &tokens,
        &beneficiaries,
        &90,
        &7,
        &vec![&env],
        &0,
        &None,
        &0,
    );

    // Owner check-in: actor and owner are the same address.
    client.check_in(&will_id, &owner);
    let owner_event = ev::find_event(
        &env,
        symbol_short!("checkin"),
        Some(will_id),
        "check_in",
    );
    let expected_owner = ev::expected_event(
        &env,
        &contract_id,
        ev::topics(&env, symbol_short!("checkin"), &[will_id]),
        (owner.clone(), owner.clone()).into_val(&env),
    );
    assert_eq!(
        owner_event, expected_owner,
        "owner check-in must emit actor == owner"
    );

    // Delegate check-in: actor is the delegate, owner remains the estate owner.
    client.check_in(&will_id, &delegate);
    let delegate_event = ev::find_event(
        &env,
        symbol_short!("checkin"),
        Some(will_id),
        "check_in",
    );
    let expected_delegate = ev::expected_event(
        &env,
        &contract_id,
        ev::topics(&env, symbol_short!("checkin"), &[will_id]),
        (delegate.clone(), owner.clone()).into_val(&env),
    );
    assert_eq!(
        delegate_event, expected_delegate,
        "delegate check-in must emit actor == delegate and owner == estate owner"
    );
}
