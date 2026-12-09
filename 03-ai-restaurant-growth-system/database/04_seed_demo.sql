-- =====================================================================
-- Demo data: a FICTIONAL restaurant ("Ember & Thyme", Mediterranean grill).
-- Menu, allergens and staff are invented for the portfolio demo.
-- Replace this file with the restaurant's real, verified menu before use.
-- =====================================================================
set search_path = rg, public, extensions;

-- ---------------------------------------------------------------------
-- Configuration (edit these rows to change the program, no rebuild needed)
-- ---------------------------------------------------------------------
insert into settings (key, value, description) values
('environment', '"demo"', 'production | demo. The test clock only works outside production.'),
('test_clock_offset_seconds', '0', 'Demo/test only: shifts app_now() forward. Ignored in production.'),
('timezone', '"Europe/Paris"', 'IANA timezone of the restaurant. All day boundaries use it.'),
('restaurant', '{
   "name": "Ember & Thyme",
   "currency": "EUR",
   "default_country_code": "33",
   "frontend_base_url": "http://localhost:8080",
   "public_review_url": "https://example.com/review-ember-and-thyme",
   "staff_email": "staff@example.com"
 }', 'Public restaurant info used in messages and the AI assistant'),
('welcome_reward', '{
   "title": "Complimentary appetizer",
   "validity_days": 24,
   "min_days_before_redeem": 1,
   "extension_days": 7,
   "max_extensions": 1,
   "extension_grace_days": 3
 }', 'QR opt-in reward. Valid from the next day through the end of day +24. One 7-day extension.'),
('birthday_campaign', '{
   "enabled": true,
   "lead_days": 7,
   "reward_title": "Free birthday dessert",
   "value_type": "free_item",
   "value": 0,
   "valid_days_after_birthday": 7
 }', 'Birthday message 7 days before; reward valid until 7 days after the birthday.'),
('referral_program', '{
   "enabled": true,
   "referrer_min_completed_visits": 1,
   "discount_percent": 15,
   "discount_validity_days": 30,
   "pending_expiry_days": 30,
   "require_referrer_same_table_same_day": true,
   "min_friend_spend_cents": 0,
   "max_rewarded_per_referrer_per_30_days": 5
 }', 'Bring-a-friend program'),
('reviews', '{"delay_minutes": 120}', 'Review request is sent this long after the visit is closed'),
('registration', '{"min_age": 16, "max_per_table_per_hour": 20}', 'Sign-up rules'),
('notifications', '{"marketing_send_local_time": "10:00", "max_attempts": 5}', 'Outbox rules'),
('visits', '{"auto_close_after_hours": 12}', 'Visits left open are closed by the daily job'),
('ai_assistant', '{"max_messages_per_session_per_hour": 30}', 'Chat abuse limit'),
('security', '{"max_failed_redemptions_per_10_min": 10}', 'Brute-force protection on reward codes'),
('retention', '{"chat_days": 180}', 'Chat transcripts are deleted after this many days');

insert into loyalty_rules (event_type, points, per_amount_cents, description) values
('visit_completed',    10, null, 'Every completed visit of a member'),
('spend',               1, 100,  '1 point per EUR 1 spent'),
('welcome_redeemed',   25, null, 'Came back and used the welcome appetizer'),
('birthday_redeemed',  25, null, 'Celebrated the birthday with us'),
('referral_referrer',  50, null, 'Brought a friend who became a member'),
('referral_friend',    25, null, 'Joined through a friend');

insert into loyalty_tiers (name, min_points, perks) values
('Bronze', 0,   'Member prices and birthday gift'),
('Silver', 200, 'Free dessert every 5th visit'),
('Gold',   500, 'Priority booking and a chef''s tasting plate twice a year');

insert into message_templates (key, purpose, subject, body_text) values
('welcome_confirmation', 'service', '{{first_name}}, your welcome reward at {{restaurant_name}} is ready',
 E'Hi {{first_name}},\n\nCongratulations! Your complimentary appetizer is waiting for you on your next visit.\nYour code: {{reward_code}} (valid for {{valid_days}} days, until {{valid_until}}).\n\nShow this code and give the last 4 digits of your phone number to our team.\n\nSee you soon,\n{{restaurant_name}}'),
('reward_reminder', 'marketing', '{{first_name}}, your appetizer is still waiting',
 E'Hey {{first_name}}! We haven\'t forgotten about you. Your complimentary appetizer is still waiting for you.\nCome visit us and enjoy your gift! We\'ve extended your reward for another {{extension_days}} days (until {{valid_until}}).\n\nYour code ends in {{code_hint}}.\n\n{{restaurant_name}}\n\nUnsubscribe: {{unsubscribe_url}}'),
('birthday', 'marketing', 'Your birthday is just around the corner!',
 E'Hi {{first_name}},\n\nYour birthday is just around the corner! We have a special surprise waiting for you: {{reward_title}}.\nCome celebrate with us. Your code: {{reward_code}} (valid until {{valid_until}}).\n\n{{restaurant_name}}\n\nUnsubscribe: {{unsubscribe_url}}'),
('review_request', 'service', 'How was your visit to {{restaurant_name}}?',
 E'Thank you for visiting us, {{first_name}}! We hope you enjoyed your meal. We\'d love to hear about your experience:\n{{review_url}}\n\n{{restaurant_name}}'),
('referral_invite', 'marketing', 'Bring a friend and enjoy {{discount_percent}}% off together',
 E'Hi {{first_name}},\n\nBring a friend and enjoy a special discount together! When your friend joins with your code {{referral_code}} and you dine together, you both get {{discount_percent}}% off your next visit.\nShare this link: {{referral_url}}\n\n{{restaurant_name}}\n\nUnsubscribe: {{unsubscribe_url}}'),
('referral_reward', 'service', 'You and {{friend_first_name}} unlocked {{discount_percent}}% off',
 E'Hi {{first_name}},\n\nThanks for dining with {{friend_first_name}}! You both get {{discount_percent}}% off your next visit.\nYour code: {{reward_code}} (valid until {{valid_until}}).\n\n{{restaurant_name}}'),
('staff_new_order', 'staff', 'New order #{{order_number}} - {{table}}',
 E'New order #{{order_number}} at {{table}} (total EUR {{total}}).\nNote: {{note}}'),
('staff_alert', 'staff', 'Guest needs help at {{table}}',
 E'{{message}}\nGuest question: {{question}}');

-- ---------------------------------------------------------------------
-- Floor
-- ---------------------------------------------------------------------
insert into dining_tables (code, label, seats)
select 'T' || lpad(n::text, 2, '0'), 'Table ' || n, case when n <= 8 then 2 else 4 end
from generate_series(1, 16) n;

-- ---------------------------------------------------------------------
-- Allergens (EU 14) and dietary tags
-- ---------------------------------------------------------------------
insert into allergens (code, name) values
('gluten','Cereals containing gluten'), ('crustaceans','Crustaceans'), ('eggs','Eggs'), ('fish','Fish'),
('peanuts','Peanuts'), ('soybeans','Soybeans'), ('milk','Milk'), ('nuts','Tree nuts'), ('celery','Celery'),
('mustard','Mustard'), ('sesame','Sesame'), ('sulphites','Sulphites'), ('lupin','Lupin'), ('molluscs','Molluscs');

insert into dietary_tags (code, name) values
('vegetarian','Vegetarian'), ('vegan','Vegan'), ('halal','Halal');

insert into menu_categories (name, sort) values
('Starters', 1), ('Mains', 2), ('To share', 3), ('Desserts', 4), ('Drinks', 5);

-- ---------------------------------------------------------------------
-- Menu (fictional). allergen_info_verified_at NULL = not verified.
-- ---------------------------------------------------------------------
insert into menu_items (slug, name, description, category_id, price_cents, is_available, is_signature, serves, spice_level, allergen_info_verified_at, allergen_verified_by, sort) values
('hummus-trio',        'Hummus trio',                 'Classic, smoked paprika and herb hummus with warm pita.',                         1,  750, true,  false, 1, 0, '2026-11-20', 'Head chef', 1),
('halloumi-fries',     'Halloumi fries',              'Crispy halloumi sticks, pomegranate and a mint yogurt dip.',                       1,  850, true,  true,  1, 0, '2026-11-20', 'Head chef', 2),
('spiced-wings',       'Spiced chicken wings',        'Chicken wings marinated in yogurt, cumin and Aleppo pepper, grilled.',             1,  900, true,  false, 1, 2, '2026-11-20', 'Head chef', 3),
('lentil-soup',        'Red lentil soup',             'Red lentils, carrot, cumin and lemon.',                                            1,  650, true,  false, 1, 1, '2026-11-20', 'Head chef', 4),
('tomato-burrata',     'Heritage tomato & burrata',   'Heritage tomatoes, burrata, basil oil and sea salt.',                              1,  950, true,  false, 1, 0, '2026-11-20', 'Head chef', 5),
('chicken-shawarma',   'Chicken shawarma plate',      'Slow-roasted chicken thigh, saffron rice, pickles, garlic toum and tahini sauce.', 2, 1750, true,  true,  1, 1, '2026-11-20', 'Head chef', 1),
('lamb-kofta',         'Lamb kofta',                  'Charcoal-grilled lamb kofta, bulgur pilaf and garlic yogurt.',                     2, 1900, true,  true,  1, 1, '2026-11-20', 'Head chef', 2),
('lemon-chicken-tagine','Lemon chicken tagine',       'Chicken with preserved lemon and green olives, couscous and toasted almonds.',     2, 1850, true,  false, 1, 0, '2026-11-20', 'Head chef', 3),
('grilled-sea-bass',   'Grilled sea bass',            'Whole sea bass fillet, roasted potatoes and salsa verde.',                         2, 2300, false, false, 1, 0, '2026-11-20', 'Head chef', 4),
('falafel-bowl',       'Falafel bowl',                'Herb falafel, quinoa, roasted vegetables, pickled cabbage and tahini.',            2, 1500, true,  false, 1, 0, '2026-11-20', 'Head chef', 5),
('aubergine-moussaka', 'Aubergine & lentil moussaka', 'Layers of aubergine, spiced lentils and tomato under a baked bechamel.',            2, 1650, true,  false, 1, 0, '2026-11-20', 'Head chef', 6),
('chefs-special',      'Chef''s special of the day',  'A daily dish from the chef. Ask your server what is cooking today.',               2, 2100, true,  false, 1, 0, null,         null,        7),
('mixed-grill-for-two','Mixed grill for two',         'Chicken shawarma, lamb kofta, grilled halloumi, saffron rice, salad, pita and three sauces.', 3, 4200, true, true, 2, 1, '2026-11-20', 'Head chef', 1),
('baklava',            'Pistachio baklava',           'Layers of filo, pistachio and walnut, orange-blossom honey syrup.',                4,  650, true,  false, 1, 0, '2026-11-20', 'Head chef', 1),
('panna-cotta',        'Orange blossom panna cotta',  'Set cream with orange blossom and a citrus salad.',                                4,  700, true,  false, 1, 0, '2026-11-20', 'Head chef', 2),
('chocolate-sorbet',   'Dark chocolate sorbet',       'Dairy-free dark chocolate sorbet.',                                                4,  550, true,  false, 1, 0, '2026-11-20', 'Head chef', 3),
('mint-lemonade',      'Mint lemonade',               'Fresh lemon, mint and a little cane sugar.',                                       5,  450, true,  false, 1, 0, '2026-11-20', 'Head chef', 1),
('ayran',              'Ayran',                       'Chilled salted yogurt drink.',                                                     5,  350, true,  false, 1, 0, '2026-11-20', 'Head chef', 2);

-- Ingredients: (dish slug, ingredient, removable)
-- Two statements on purpose: rows inserted by a data-modifying CTE are not visible to the
-- rest of the same statement, so ingredients must exist before they are linked.
create temp table seed_ingredients(slug text, ing text, removable boolean);
insert into seed_ingredients values
 ('hummus-trio','chickpeas',false), ('hummus-trio','tahini',false), ('hummus-trio','lemon',false), ('hummus-trio','garlic',false),
 ('hummus-trio','smoked paprika',false), ('hummus-trio','olive oil',false), ('hummus-trio','pita bread',true),
 ('halloumi-fries','halloumi',false), ('halloumi-fries','wheat flour coating',false), ('halloumi-fries','pomegranate',true),
 ('halloumi-fries','mint yogurt dip',true),
 ('spiced-wings','chicken wings',false), ('spiced-wings','yogurt marinade',false), ('spiced-wings','cumin',false), ('spiced-wings','Aleppo pepper',false),
 ('lentil-soup','red lentils',false), ('lentil-soup','carrot',false), ('lentil-soup','onion',false), ('lentil-soup','celery',false),
 ('lentil-soup','cumin',false), ('lentil-soup','lemon',true),
 ('tomato-burrata','heritage tomatoes',false), ('tomato-burrata','burrata',false), ('tomato-burrata','basil oil',false), ('tomato-burrata','sea salt',false),
 ('chicken-shawarma','chicken thigh',false), ('chicken-shawarma','saffron rice',false), ('chicken-shawarma','pickles',true),
 ('chicken-shawarma','garlic toum',true), ('chicken-shawarma','tahini sauce',true),
 ('lamb-kofta','lamb',false), ('lamb-kofta','onion',false), ('lamb-kofta','parsley',false), ('lamb-kofta','bulgur wheat',false), ('lamb-kofta','garlic yogurt',true),
 ('lemon-chicken-tagine','chicken thigh',false), ('lemon-chicken-tagine','preserved lemon',false), ('lemon-chicken-tagine','green olives',false),
 ('lemon-chicken-tagine','couscous',false), ('lemon-chicken-tagine','toasted almonds',true),
 ('grilled-sea-bass','sea bass',false), ('grilled-sea-bass','roasted potatoes',false), ('grilled-sea-bass','salsa verde (anchovy, capers, mustard)',true),
 ('falafel-bowl','falafel (chickpeas, herbs)',false), ('falafel-bowl','quinoa',false), ('falafel-bowl','roasted vegetables',false),
 ('falafel-bowl','pickled cabbage',true), ('falafel-bowl','tahini',true),
 ('aubergine-moussaka','aubergine',false), ('aubergine-moussaka','lentils',false), ('aubergine-moussaka','tomato',false), ('aubergine-moussaka','bechamel (milk, flour, egg)',false),
 ('mixed-grill-for-two','chicken thigh',false), ('mixed-grill-for-two','lamb',false), ('mixed-grill-for-two','bulgur wheat',false),
 ('mixed-grill-for-two','halloumi',false), ('mixed-grill-for-two','saffron rice',false), ('mixed-grill-for-two','pita bread',true), ('mixed-grill-for-two','tahini sauce',true),
 ('baklava','filo pastry',false), ('baklava','pistachio',false), ('baklava','walnut',false), ('baklava','butter',false), ('baklava','honey',false),
 ('panna-cotta','cream',false), ('panna-cotta','gelatine (beef)',false), ('panna-cotta','orange blossom water',false), ('panna-cotta','citrus',true),
 ('chocolate-sorbet','dark chocolate',false), ('chocolate-sorbet','cocoa',false), ('chocolate-sorbet','cane sugar',false),
 ('mint-lemonade','lemon',false), ('mint-lemonade','mint',false), ('mint-lemonade','cane sugar',true),
 ('ayran','yogurt',false), ('ayran','salt',false);
insert into ingredients (name) select distinct ing from seed_ingredients on conflict (name) do nothing;
insert into menu_item_ingredients (menu_item_id, ingredient_id, removable)
select m.id, i.id, d.removable from seed_ingredients d join menu_items m on m.slug = d.slug join ingredients i on i.name = d.ing;
drop table seed_ingredients;

-- Allergens: (dish slug, allergen, presence, note)
insert into menu_item_allergens (menu_item_id, allergen_code, presence, note)
select m.id, a.allergen, a.presence, a.note from (values
 ('hummus-trio','sesame','contains','tahini'), ('hummus-trio','gluten','contains','pita bread (can be left out)'),
 ('halloumi-fries','milk','contains',null), ('halloumi-fries','gluten','contains','flour coating'),
 ('spiced-wings','milk','contains','yogurt marinade'), ('spiced-wings','mustard','may_contain','shared grill'),
 ('lentil-soup','celery','contains',null), ('lentil-soup','gluten','may_contain','prepared in a kitchen that uses flour'),
 ('tomato-burrata','milk','contains',null),
 ('chicken-shawarma','sesame','contains','tahini sauce'),
 ('lamb-kofta','gluten','contains','bulgur'), ('lamb-kofta','milk','contains','garlic yogurt'),
 ('lemon-chicken-tagine','gluten','contains','couscous'), ('lemon-chicken-tagine','nuts','contains','almonds'),
 ('grilled-sea-bass','fish','contains','sea bass and anchovy'), ('grilled-sea-bass','mustard','contains','salsa verde'),
 ('falafel-bowl','sesame','contains','tahini'), ('falafel-bowl','gluten','may_contain','shared fryer'),
 ('aubergine-moussaka','milk','contains',null), ('aubergine-moussaka','gluten','contains',null), ('aubergine-moussaka','eggs','contains',null),
 ('mixed-grill-for-two','gluten','contains','pita and bulgur'), ('mixed-grill-for-two','milk','contains','halloumi'), ('mixed-grill-for-two','sesame','contains','tahini'),
 ('baklava','gluten','contains',null), ('baklava','nuts','contains','pistachio, walnut'), ('baklava','milk','contains','butter'),
 ('panna-cotta','milk','contains',null),
 ('chocolate-sorbet','nuts','may_contain','made in a kitchen that uses nuts'), ('chocolate-sorbet','soybeans','contains','soy lecithin in the chocolate'),
 ('ayran','milk','contains',null)
) a(slug, allergen, presence, note) join menu_items m on m.slug = a.slug;

insert into menu_item_dietary_tags (menu_item_id, tag_code)
select m.id, t.tag from (values
 ('hummus-trio','vegan'), ('hummus-trio','vegetarian'), ('halloumi-fries','vegetarian'), ('spiced-wings','halal'),
 ('lentil-soup','vegan'), ('lentil-soup','vegetarian'), ('tomato-burrata','vegetarian'),
 ('chicken-shawarma','halal'), ('lamb-kofta','halal'), ('lemon-chicken-tagine','halal'),
 ('falafel-bowl','vegan'), ('falafel-bowl','vegetarian'), ('aubergine-moussaka','vegetarian'), ('mixed-grill-for-two','halal'),
 ('baklava','vegetarian'), ('chocolate-sorbet','vegan'), ('chocolate-sorbet','vegetarian'),
 ('mint-lemonade','vegan'), ('mint-lemonade','vegetarian'), ('ayran','vegetarian')
) t(slug, tag) join menu_items m on m.slug = t.slug;

insert into menu_item_modifiers (menu_item_id, name, price_delta_cents)
select m.id, x.name, x.delta from (values
 ('chicken-shawarma','Extra chicken',400), ('chicken-shawarma','Swap rice for salad',0),
 ('halloumi-fries','Extra dip',100), ('falafel-bowl','Add grilled halloumi',300),
 ('mixed-grill-for-two','Extra pita',150), ('hummus-trio','Extra pita',150)
) x(slug, name, delta) join menu_items m on m.slug = x.slug;

-- ---------------------------------------------------------------------
-- Demo staff. Tokens are for the local demo only; rotate them for real use:
--   insert into rg.staff_users (name, role, token_hash) values ('Name','staff', rg.sha256_hex('<long random token>'));
-- ---------------------------------------------------------------------
insert into staff_users (name, role, token_hash) values
('Anna (floor)',   'staff',   sha256_hex('demo-staff-token-change-me')),
('Omar (manager)', 'manager', sha256_hex('demo-manager-token-change-me'));
