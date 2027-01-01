//! Store-level device push token CRUD: upsert is idempotent per (account,
//! device) and updates the token; delete removes it; load returns a couple's
//! own tokens only.

mod common;

use littlelove_api::push_tokens::{
    delete_token, delete_token_value, tokens_for_account, upsert_token, voip_tokens_for,
    KIND_ALERT, KIND_VOIP,
};

#[tokio::test]
#[serial_test::serial]
async fn upsert_is_idempotent_and_updates_token() {
    let store = common::fresh_store().await;
    let (court, _kait) = common::seed_two_humans(&store).await;

    upsert_token(
        store.pool(),
        court,
        "dev-1",
        "tokenAAAA",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();
    // Re-register same device with a refreshed token: still one row, new value.
    upsert_token(
        store.pool(),
        court,
        "dev-1",
        "tokenBBBB",
        "production",
        KIND_ALERT,
    )
    .await
    .unwrap();

    let tokens = tokens_for_account(store.pool(), court).await.unwrap();
    assert_eq!(tokens.len(), 1, "one row per (account, device)");
    assert_eq!(tokens[0].apns_token, "tokenBBBB");
    assert_eq!(tokens[0].environment, "production");
}

#[tokio::test]
#[serial_test::serial]
async fn delete_by_device_and_by_value() {
    let store = common::fresh_store().await;
    let (court, _kait) = common::seed_two_humans(&store).await;

    upsert_token(
        store.pool(),
        court,
        "dev-1",
        "tokAAA",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();
    upsert_token(
        store.pool(),
        court,
        "dev-2",
        "tokBBB",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();

    delete_token(store.pool(), court, "dev-1").await.unwrap();
    let after = tokens_for_account(store.pool(), court).await.unwrap();
    assert_eq!(after.len(), 1);
    assert_eq!(after[0].apns_token, "tokBBB");

    // Token-hygiene path: delete by the token value (device id unknown to APNs).
    delete_token_value(store.pool(), court, "tokBBB")
        .await
        .unwrap();
    assert!(tokens_for_account(store.pool(), court)
        .await
        .unwrap()
        .is_empty());
}

#[tokio::test]
#[serial_test::serial]
async fn alert_and_voip_tokens_coexist_per_device() {
    let store = common::fresh_store().await;
    let (court, _kait) = common::seed_two_humans(&store).await;

    // The same device registers both an alert and a voip token (distinct rows).
    upsert_token(
        store.pool(),
        court,
        "dev-1",
        "alertTOK",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();
    upsert_token(
        store.pool(),
        court,
        "dev-1",
        "voipTOK",
        "sandbox",
        KIND_VOIP,
    )
    .await
    .unwrap();

    // The alert path sees only the alert token...
    let alert = tokens_for_account(store.pool(), court).await.unwrap();
    assert_eq!(alert.len(), 1);
    assert_eq!(alert[0].apns_token, "alertTOK");

    // ...and the voip path sees only the voip token.
    let voip = voip_tokens_for(store.pool(), court).await.unwrap();
    assert_eq!(voip.len(), 1);
    assert_eq!(voip[0].apns_token, "voipTOK");
}

#[tokio::test]
#[serial_test::serial]
async fn registering_a_phone_removes_it_from_the_account_that_had_it() {
    // Sign-out can happen offline, so the server may still hold the phone for
    // the first account when the second one signs in on it.
    let store = common::fresh_store().await;
    let (court, kait) = common::seed_two_humans(&store).await;
    for (token, kind) in [("alertOLD", KIND_ALERT), ("voipOLD", KIND_VOIP)] {
        upsert_token(store.pool(), court, "phone", token, "sandbox", kind)
            .await
            .unwrap();
    }
    // Another of court's devices, which must stay.
    upsert_token(
        store.pool(),
        court,
        "ipad",
        "ipadTOK",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();

    // Same device id, new token: both of court's rows for it go.
    upsert_token(
        store.pool(),
        kait,
        "phone",
        "alertNEW",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();

    let tokens: Vec<String> = tokens_for_account(store.pool(), court)
        .await
        .unwrap()
        .into_iter()
        .map(|t| t.apns_token)
        .collect();
    assert_eq!(tokens, ["ipadTOK"]);
    assert!(voip_tokens_for(store.pool(), court)
        .await
        .unwrap()
        .is_empty());
    let kaits = tokens_for_account(store.pool(), kait).await.unwrap();
    assert_eq!(kaits.len(), 1);
    assert_eq!(kaits[0].apns_token, "alertNEW");
}

#[tokio::test]
#[serial_test::serial]
async fn registering_a_token_removes_it_from_the_account_that_had_it() {
    // The same token under a new device id: the app was reinstalled.
    let store = common::fresh_store().await;
    let (court, kait) = common::seed_two_humans(&store).await;
    upsert_token(
        store.pool(),
        court,
        "old-id",
        "sameTOK",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();
    upsert_token(
        store.pool(),
        kait,
        "new-id",
        "sameTOK",
        "sandbox",
        KIND_ALERT,
    )
    .await
    .unwrap();

    assert!(tokens_for_account(store.pool(), court)
        .await
        .unwrap()
        .is_empty());
    assert_eq!(
        tokens_for_account(store.pool(), kait).await.unwrap().len(),
        1
    );
}

#[tokio::test]
#[serial_test::serial]
async fn two_accounts_registering_one_phone_at_once_leave_one_owner() {
    let store = common::fresh_store().await;
    let (court, kait) = common::seed_two_humans(&store).await;
    for round in 0..20 {
        let token = format!("tok{round}");
        let (a, b) = tokio::join!(
            upsert_token(store.pool(), court, "phone", &token, "sandbox", KIND_ALERT),
            upsert_token(store.pool(), kait, "phone", &token, "sandbox", KIND_ALERT),
        );
        a.unwrap();
        b.unwrap();
        let owners = tokens_for_account(store.pool(), court).await.unwrap().len()
            + tokens_for_account(store.pool(), kait).await.unwrap().len();
        assert_eq!(owners, 1, "round {round}");
    }
}

#[tokio::test]
#[serial_test::serial]
async fn a_token_under_a_new_device_id_replaces_the_old_row_in_the_same_account() {
    // Two rows would get that phone every push twice.
    let store = common::fresh_store().await;
    let (court, _kait) = common::seed_two_humans(&store).await;
    for (device, token, kind) in [
        ("old-id", "alertTOK", KIND_ALERT),
        ("old-id", "voipTOK", KIND_VOIP),
        ("ipad", "ipadTOK", KIND_ALERT),
        ("new-id", "alertTOK", KIND_ALERT),
    ] {
        upsert_token(store.pool(), court, device, token, "sandbox", kind)
            .await
            .unwrap();
    }

    let mut alert: Vec<String> = tokens_for_account(store.pool(), court)
        .await
        .unwrap()
        .into_iter()
        .map(|t| t.apns_token)
        .collect();
    alert.sort();
    assert_eq!(alert, ["alertTOK", "ipadTOK"]);
    // The old id's VoIP token is a different one, so it stays until it's
    // registered again too.
    assert_eq!(voip_tokens_for(store.pool(), court).await.unwrap().len(), 1);
}
