#![cfg(test)]

//! Verification test for the contract's public interface.
//! This test ensures the contract compiles and the main entry points
//! are accessible, as part of documentation improvements (issue #198).

use soroban_sdk::{
    testutils::{Address as _, Ledger},
    token::StellarAssetClient,
    vec, Address, Env,
};

use crate::{Allocation, Beneficiary, WillContract, WillContractClient};

/// Minimal two-token fixture where one token can be temporarily paused
/// (refusing transfers) while the other keeps working.
mod refusing_token {
    use soroban_sdk::{contract, contractimpl, contracttype, Address, Env};

    #[contracttype]
    #[derive(Clone)]
    pub enum DataKey {
        Admin,
        Balance(Address),
        Paused,
    }

    #[contract]
    pub struct RefusingToken;

    #[contractimpl]
    impl RefusingToken {
        pub fn initialize(env: Env, admin: Address) {
            env.storage().instance().set(&DataKey::Admin, &admin);
            env.storage().instance().set(&DataKey::Paused, &false);
        }

        pub fn set_paused(env: Env, paused: bool) {
            env.storage().instance().set(&DataKey::Paused, &paused);
        }

        pub fn mint(env: Env, to: Address, amount: i128) {
            let key = DataKey::Balance(to.clone());
            let current: i128 = env.storage().persistent().get(&key).unwrap_or(0);
            env.storage().persistent().set(&key, &(current + amount));
        }

        pub fn balance(env: Env, id: Address) -> i128 {
            env.storage()
                .persistent()
                .get(&DataKey::Balance(id))
                .unwrap_or(0)
        }

        pub fn transfer(env: Env, from: Address, to: Address, amount: i128) {
            let paused: bool = env.storage().instance().get(&DataKey::Paused).unwrap_or(false);
            if paused {
                panic!("token temporarily paused");
            }
            let from_key = DataKey::Balance(from.clone());
            let from_balance: i128 = env.storage().persistent().get(&from_key).unwrap_or(0);
            assert!(from_balance >= amount, "insufficient balance");
            env.storage()
                .persistent()
                .set(&from_key, &(from_balance - amount));
            let to_key = DataKey::Balance(to.clone());
            let to_balance: i128 = env.storage().persistent().get(&to_key).unwrap_or(0);
            env.storage()
                .persistent()
                .set(&to_key, &(to_balance + amount));
        }
    }
}

#[test]
fn contract_interface_is_available() {
    let env = Env::default();
    env.mock_all_auths();
    env.ledger().set_timestamp(1_700_000_000);

    let owner = Address::generate(&env);
    let sac = env.register_stellar_asset_contract_v2(owner.clone());
    let token_address = sac.address();
    StellarAssetClient::new(&env, &token_address).mint(&owner, &1_000_000);

    let contract_id = env.register(WillContract, ());
    let client = WillContractClient::new(&env, &contract_id);

    let beneficiary = Address::generate(&env);

    // Test that main entry points are accessible
    // create_will
    let will_id = client.create_will(
        &owner,
        &vec![&env, (token_address.clone(), 100_000_i128)],
        &vec![
            &env,
            Beneficiary {
                address: beneficiary.clone(),
                allocation: Allocation::Percentage(10_000),
            },
        ],
        &90,
        &7,
        &vec![&env],
        &0,
        &None,
        &0,
    );

    // get_will
    let will = client.get_will(&will_id);
    assert_eq!(will.id, will_id);

    // get_will_status
    let status = client.get_will_status(&will_id);
    assert_eq!(status, will.status);

    // get_time_until_deadline
    let deadline = client.get_time_until_deadline(&will_id);
    assert!(deadline.is_some());

    // get_wills_by_owner
    let owner_wills = client.get_wills_by_owner(&owner, &None, &10);
    assert!(!owner_wills.is_empty());

    // get_wills_by_beneficiary
    let beneficiary_wills = client.get_wills_by_beneficiary(&beneficiary, &None, &10);
    assert!(!beneficiary_wills.is_empty());

    // get_protocol_stats
    let stats = client.get_protocol_stats();
    assert!(!stats.total_locked_by_token.is_empty());

    // get_contract_version
    let version = client.get_contract_version();
    assert!(version > 0);

    // get_failed_payout_amount (issue #212): no record yet -> documented empty result
    let failed_amount = client.get_failed_payout_amount(&will_id, &token_address, &beneficiary);
    assert!(failed_amount.is_none());

    // get_guardian_cancel_vote_status (issue #214): no vote -> documented empty result
    let cancel_vote = client.get_guardian_cancel_vote_status(&will_id, &owner);
    assert!(cancel_vote.is_none());
}

#[test]
fn owner_refund_isolates_unavailable_token() {
    let env = Env::default();
    env.mock_all_auths();
    env.ledger().set_timestamp(1_700_000_000);

    let owner = Address::generate(&env);

    // Token A: conforming Stellar asset.
    let sac_a = env.register_stellar_asset_contract_v2(owner.clone());
    let token_a = sac_a.address();
    StellarAssetClient::new(&env, &token_a).mint(&owner, &1_000_000);

    // Token B: fixture that can temporarily refuse transfers.
    let token_b = env.register(refusing_token::RefusingToken, ());
    let token_b_client = refusing_token::RefusingTokenClient::new(&env, &token_b);
    token_b_client.initialize(&owner);
    token_b_client.mint(&owner, &1_000_000);

    let contract_id = env.register(WillContract, ());
    let client = WillContractClient::new(&env, &contract_id);

    let beneficiary = Address::generate(&env);

    let will_id = client.create_will(
        &owner,
        &vec![
            &env,
            (token_a.clone(), 100_000_i128),
            (token_b.clone(), 100_000_i128),
        ],
        &vec![
            &env,
            Beneficiary {
                address: beneficiary.clone(),
                allocation: Allocation::Percentage(10_000),
            },
        ],
        &90,
        &7,
        &vec![&env],
        &0,
        &None,
        &0,
    );

    // Token B refuses transfers while the owner cancels.
    token_b_client.set_paused(&true);

    client.cancel_will(&will_id, &owner);

    // The available asset refund completes despite the refusing token.
    let owner_a = soroban_sdk::token::TokenClient::new(&env, &token_a).balance(&owner);
    assert_eq!(owner_a, 1_000_000);

    // The undelivered owner amount is recoverable exactly once.
    let deferred = client.get_failed_payout_amount(&will_id, &token_b, &owner);
    assert_eq!(deferred, Some(100_000_i128));

    // Cancellation statistics and indexes stay consistent.
    let stats = client.get_protocol_stats();
    assert!(!stats.total_locked_by_token.is_empty());
    let owner_wills = client.get_wills_by_owner(&owner, &None, &10);
    assert!(owner_wills.iter().all(|w| w.id != will_id));

    // Unpause and recover the deferred asset.
    token_b_client.set_paused(&false);
    client.retry_failed_payout(&will_id, &token_b, &owner);

    assert_eq!(token_b_client.balance(&owner), 1_000_000);
    assert!(client
        .get_failed_payout_amount(&will_id, &token_b, &owner)
        .is_none());

    // Exactly-once: a second retry must not double-pay.
    let second = client.try_retry_failed_payout(&will_id, &token_b, &owner);
    assert!(second.is_err());
    assert_eq!(token_b_client.balance(&owner), 1_000_000);
}

/// Fixture-based tests for `scripts/gen-api-table.py` (issues #401-#404).
mod api_table_generator {
    use std::fs;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Output};
    use std::sync::atomic::{AtomicUsize, Ordering};

    static COUNTER: AtomicUsize = AtomicUsize::new(0);

    fn script_path() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("..")
            .join("..")
            .join("scripts")
            .join("gen-api-table.py")
    }

    fn temp_dir(label: &str) -> PathBuf {
        let n = COUNTER.fetch_add(1, Ordering::SeqCst);
        let dir = std::env::temp_dir().join(format!(
            "gen_api_table_{}_{}_{}",
            label,
            std::process::id(),
            n
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    fn run_generator(dir: &Path, args: &[&str]) -> Output {
        Command::new("python3")
            .arg(script_path())
            .args(args)
            .current_dir(dir)
            .output()
            .expect("run gen-api-table.py")
    }

    fn combined_output(output: &Output) -> String {
        format!(
            "{}{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        )
    }

    const README_WITH_MARKERS: &str = "# API\n\n<!-- BEGIN API TABLE -->\nold\n<!-- END API TABLE -->\n";

    fn write_readme(dir: &Path, content: &str) -> PathBuf {
        let path = dir.join("README.md");
        fs::write(&path, content).expect("write README");
        path
    }

    #[test]
    fn unknown_option_is_rejected_without_writing() {
        let dir = temp_dir("unknown_option");
        let readme = write_readme(&dir, README_WITH_MARKERS);

        let output = run_generator(&dir, &["--chek"]);

        assert!(!output.status.success(), "unknown flag must exit nonzero");
        let text = combined_output(&output).to_lowercase();
        assert!(
            text.contains("usage"),
            "expected usage message, got: {}",
            combined_output(&output)
        );
        assert_eq!(
            fs::read(&readme).expect("read README"),
            README_WITH_MARKERS.as_bytes(),
            "README must be unchanged after rejected option"
        );
    }

    #[test]
    fn missing_begin_delimiter_is_reported() {
        let dir = temp_dir("missing_begin");
        let content = "# API\n\nold\n<!-- END API TABLE -->\n";
        let readme = write_readme(&dir, content);

        let output = run_generator(&dir, &[]);

        assert!(!output.status.success());
        assert!(
            combined_output(&output).contains("BEGIN API TABLE"),
            "diagnostic must name the offending marker, got: {}",
            combined_output(&output)
        );
        assert_eq!(fs::read(&readme).expect("read README"), content.as_bytes());
    }

    #[test]
    fn missing_end_delimiter_is_reported() {
        let dir = temp_dir("missing_end");
        let content = "# API\n\n<!-- BEGIN API TABLE -->\nold\n";
        let readme = write_readme(&dir, content);

        let output = run_generator(&dir, &[]);

        assert!(!output.status.success());
        assert!(
            combined_output(&output).contains("END API TABLE"),
            "diagnostic must name the offending marker, got: {}",
            combined_output(&output)
        );
        assert_eq!(fs::read(&readme).expect("read README"), content.as_bytes());
    }

    #[test]
    fn reversed_delimiters_are_reported() {
        let dir = temp_dir("reversed");
        let content = "# API\n\n<!-- END API TABLE -->\nold\n<!-- BEGIN API TABLE -->\n";
        let readme = write_readme(&dir, content);

        let output = run_generator(&dir, &[]);

        assert!(!output.status.success());
        let text = combined_output(&output);
        assert!(
            text.contains("BEGIN API TABLE") || text.contains("END API TABLE"),
            "diagnostic must name the offending marker, got: {}",
            text
        );
        assert_eq!(fs::read(&readme).expect("read README"), content.as_bytes());
    }

    #[test]
    fn repeated_delimiters_are_reported() {
        let dir = temp_dir("repeated");
        let content = "# API\n\n<!-- BEGIN API TABLE -->\nold\n<!-- END API TABLE -->\n\
                       <!-- BEGIN API TABLE -->\nold2\n<!-- END API TABLE -->\n";
        let readme = write_readme(&dir, content);

        let output = run_generator(&dir, &[]);

        assert!(!output.status.success());
        let text = combined_output(&output);
        assert!(
            text.contains("BEGIN API TABLE") || text.contains("END API TABLE"),
            "diagnostic must name the offending marker, got: {}",
            text
        );
        assert_eq!(fs::read(&readme).expect("read README"), content.as_bytes());
    }

    const FIXTURE_LIB_RS: &str = r#"
use soroban_sdk::{contract, contractimpl, Env, Vec};

#[contract]
pub struct FixtureContract;

#[contractimpl]
impl FixtureContract {
    pub fn create_will(
        env: Env,
        owner: soroban_sdk::Address,
        amounts: Vec<Vec<i128>>,
        bounds: (u32, u32),
        note: Option<soroban_sdk::String>,
    ) -> u64 {
        0
    }

    pub fn get_will(env: Env, id: u64) -> u64 {
        id
    }
}

pub fn unrelated_public_helper(env: Env, value: u64) -> u64 {
    value
}
"#;

    fn run_fixture_generation(label: &str) -> String {
        let dir = temp_dir(label);
        let src_dir = dir.join("contracts").join("will").join("src");
        fs::create_dir_all(&src_dir).expect("create src dir");
        fs::write(src_dir.join("lib.rs"), FIXTURE_LIB_RS).expect("write lib.rs");
        let readme = write_readme(&dir, README_WITH_MARKERS);

        let output = run_generator(&dir, &[]);
        assert!(
            output.status.success(),
            "generator failed: {}",
            combined_output(&output)
        );
        fs::read_to_string(&readme).expect("read generated README")
    }

    #[test]
    fn only_contract_entrypoints_are_listed() {
        let readme = run_fixture_generation("entrypoints");

        assert!(readme.contains("create_will"), "missing create_will: {}", readme);
        assert!(readme.contains("get_will"), "missing get_will: {}", readme);
        assert!(
            !readme.contains("unrelated_public_helper"),
            "unrelated public helper must not appear: {}",
            readme
        );
    }

    #[test]
    fn parameter_types_are_rendered_without_env() {
        let readme = run_fixture_generation("param_types");

        assert!(
            readme.contains("Vec<Vec<i128>>"),
            "nested vector type missing: {}",
            readme
        );
        assert!(
            readme.contains("(u32, u32)"),
            "tuple type missing: {}",
            readme
        );
        assert!(
            readme.contains("Option<soroban_sdk::String>"),
            "optional type missing: {}",
            readme
        );
        assert!(
            !readme.contains("Env"),
            "host Env argument must not be exposed: {}",
            readme
        );
    }
}
