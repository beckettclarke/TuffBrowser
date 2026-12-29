use super::*;

#[test]
fn only_manager_actions_and_well_formed_ids_are_accepted() {
    assert!(Action::parse("passwords.copy", &json!({})).is_err());
    assert!(Action::parse("passwords.edit", &json!({"id":"invalid"})).is_err());
    assert!(Action::parse("cards.edit", &json!({"id":Uuid::new_v4()})).is_err());
    assert!(Action::parse("passwords.reveal", &json!({"id":Uuid::new_v4()})).is_err());
    let copy = Action::parse("passwords.copy", &json!({"id":Uuid::new_v4()})).unwrap();
    assert!(copy.item(&json!({"unavailable":true,"logins":[]})).is_err());
    assert!(
        copy.item(&json!({"unavailable":false,"logins":[]}))
            .is_err()
    );
    assert!(copy.save(&[]).is_err());
}

#[test]
fn new_login_uses_only_the_origin_and_keeps_password_whitespace() {
    let action = Action::parse("passwords.edit", &json!({"password":"ignored"})).unwrap();
    let form = action.form(&Value::Null, &Value::Null).unwrap();
    assert_eq!(form["fields"][2]["value"], "");
    let mut fields =
        [" Example.org:8080/login?x=1 ", " alice ", " a b ", " key "].map(String::from);
    let (method, saved) = action.save(&fields).unwrap();
    assert_eq!(method, "passwords.save");
    assert_eq!(
        saved,
        json!({"origin":"https://example.org:8080","username":"alice","password":" a b ","totp":"key"})
    );
    fields[2].clear();
    assert!(action.save(&fields).is_err());
    assert!(origin("file:///local").is_none());
    assert!(origin("https://user@example.org").is_none());
    assert!(origin("").is_none());
}

#[test]
fn login_edits_mask_both_secrets_and_can_clear_the_code_key() {
    let id = Uuid::new_v4();
    let action = Action::parse("passwords.edit", &json!({"id":id})).unwrap();
    let item = json!({"id":id,"host":"example.org","username":"alice","hasCode":true});
    let form = action
        .form(&item, &json!({"password":"example","totp":"key"}))
        .unwrap();
    assert_eq!(form["fields"][1]["secure"], true);
    assert_eq!(form["fields"][2]["secure"], true);
    assert_eq!(form["fields"][2]["value"], "key");
    let (method, saved) = action
        .save(&["bob", "changed", ""].map(String::from))
        .unwrap();
    assert_eq!(method, "passwords.update");
    assert_eq!(
        saved,
        json!({"id":id,"username":"bob","password":"changed","totp":""})
    );
    assert!(action.form(&item, &Value::Null).is_err());
    assert!(action.form(&item, &json!({"password":"example"})).is_err());
}

#[test]
fn cards_must_match_the_profile_list_and_have_a_number_to_edit() {
    let (id, profile) = (Uuid::new_v4(), Uuid::new_v4());
    let action = Action::parse("cards.edit", &json!({"id":id,"profile":profile})).unwrap();
    assert!(action.item(&json!([{"id":Uuid::new_v4()}])).is_err());
    let item = action
        .item(
            &json!([{"id":id.to_string().to_uppercase(),"label":"Card •••• 1111",
        "name":"Alice","expiry":"01/88","nickname":"Personal"}]),
        )
        .unwrap();
    assert_eq!(action.reason(&item).unwrap(), "Edit Card •••• 1111 in Tuff");
    assert!(action.form(&item, &Value::Null).is_err());
    let form = action
        .form(&item, &json!({"number":"4111111111111111"}))
        .unwrap();
    assert_eq!(form["fields"][0]["secure"], true);
    let (method, saved) = action
        .save(&["4111111111111111", "01/88", "Alice", "Work"].map(String::from))
        .unwrap();
    assert_eq!(method, "cards.save");
    assert_eq!(saved["profile"], json!(profile));
    assert_eq!(saved["id"], json!(id));
    assert_eq!(saved["nickname"], "Work");
    assert!(action.save(&[]).is_err());
}
