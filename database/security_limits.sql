-- =====================================================================================
-- DERMALYTICS — SECURITY FIX AND USAGE LIMITS (advisor review, December 2026)
--
-- Run in Supabase (SQL Editor) after profile_fields.sql. Safe to run again.
--
--   1. The administrator role can never come from a sign-up. Before, the sign-up
--      trigger reused any USERS row with the same email and kept its role, so whoever
--      signed up first with a staff email that was not linked yet became administrator.
--      Now a sign-up with a staff email is refused, unless the project owner has opened
--      a one-time link for exactly that email (STAFF_LINK_EMAIL, see the end); the
--      link closes itself as soon as it is used.
--   2. A client account can hold at most MAX_UPCOMING_BOOKINGS (3) upcoming bookings,
--      so an account made with a fake email cannot fill the calendar.
--   3. A client account can run at most MAX_DAILY_ANALYSES (10) skin analyses a day.
--      The model API asks analyses_left_today() before running the model.
--
-- Both limits are rows in SYSTEM_SETTINGS: changing the value there changes the rule.
-- =====================================================================================

SET timezone = 'Asia/Beirut';

INSERT INTO system_settings (setting_key, setting_value, description) VALUES
    ('MAX_UPCOMING_BOOKINGS', '3',  'Most upcoming (scheduled) appointments one client account may hold'),
    ('MAX_DAILY_ANALYSES',    '10', 'Most Dermalytics skin analyses one client account may run per day'),
    ('STAFF_LINK_EMAIL',      '',   'One-time: the staff email allowed to link its login at sign-up (empty = none)')
ON CONFLICT (setting_key) DO NOTHING;


-- =====================================================================================
-- 1. SIGN-UP TRIGGER: STAFF ROWS ARE NEVER LINKED BY A SIGN-UP
--    (same as profile_fields.sql, plus the staff check marked NEW)
-- =====================================================================================

CREATE OR REPLACE FUNCTION public.handle_new_auth_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
SET timezone = 'Asia/Beirut'
AS $$
DECLARE
    v_first  VARCHAR(50) := LEFT(COALESCE(NULLIF(TRIM(NEW.raw_user_meta_data->>'first_name'), ''), SPLIT_PART(NEW.email, '@', 1)), 50);
    v_last   VARCHAR(50) := LEFT(COALESCE(NULLIF(TRIM(NEW.raw_user_meta_data->>'last_name'),  ''), '-'), 50);
    v_phone  VARCHAR(20) := LEFT(COALESCE(NULLIF(TRIM(NEW.raw_user_meta_data->>'phone'),      ''), '-'), 20);
    v_gender VARCHAR(10) := NULLIF(TRIM(NEW.raw_user_meta_data->>'gender'), '');
    v_dob    DATE;
    v_user   BIGINT;
    v_role   SMALLINT;
BEGIN
    -- an unreadable or unrealistic date is simply ignored (the client can fix it later)
    BEGIN
        v_dob := NULLIF(NEW.raw_user_meta_data->>'date_of_birth', '')::DATE;
        IF v_dob > CURRENT_DATE - INTERVAL '10 years' OR v_dob < DATE '1900-01-01' THEN
            v_dob := NULL;
        END IF;
    EXCEPTION WHEN others THEN
        v_dob := NULL;
    END;

    -- the USERS row: reuse one with the same email, otherwise create it
    SELECT u.user_id, u.role_id INTO v_user, v_role FROM users u WHERE LOWER(u.email) = LOWER(NEW.email);

    -- NEW: a staff row (1 Administrator, 2 Specialist) is never taken over by a sign-up,
    -- unless the project owner opened the one-time link for exactly this email
    IF v_role IN (1, 2) THEN
        IF LOWER(NEW.email) <> LOWER(COALESCE((SELECT s.setting_value FROM system_settings s
                                                 WHERE s.setting_key = 'STAFF_LINK_EMAIL'), '')) THEN
            RAISE EXCEPTION 'This email belongs to a clinic staff account. Please contact the clinic.'
                USING ERRCODE = 'DRM10';
        END IF;
        UPDATE system_settings SET setting_value = '' WHERE setting_key = 'STAFF_LINK_EMAIL';
    END IF;

    IF v_user IS NULL THEN
        v_user := nextval('seq_user');
        v_role := 3;
        INSERT INTO users (user_id, role_id, username, email, password_hash, is_active, created_at)
        VALUES (v_user, 3, LEFT(SPLIT_PART(NEW.email, '@', 1), 45) || '_' || v_user,
                NEW.email, NULL, 'Y', LOCALTIMESTAMP);
    END IF;

    UPDATE users SET auth_id = NEW.id WHERE user_id = v_user;

    -- the CUSTOMERS row (clients only): link one with the same email, otherwise create it
    IF v_role = 3 AND NOT EXISTS (SELECT 1 FROM customers c WHERE c.user_id = v_user) THEN
        UPDATE customers c
           SET user_id       = v_user,
               gender        = COALESCE(c.gender, v_gender),
               date_of_birth = COALESCE(c.date_of_birth, v_dob)
         WHERE LOWER(c.email) = LOWER(NEW.email) AND c.user_id IS NULL;

        IF NOT FOUND THEN
            INSERT INTO customers (customer_id, first_name, last_name, email, phone_number, gender, date_of_birth,
                                   user_id, registration_date, acquisition_channel, customer_status)
            VALUES (nextval('seq_customer'), v_first, v_last, NEW.email, v_phone, v_gender, v_dob,
                    v_user, CURRENT_DATE, 'Website', 'Active');
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

REVOKE EXECUTE ON FUNCTION handle_new_auth_user() FROM PUBLIC, anon, authenticated;


-- =====================================================================================
-- 2. BOOKING: AT MOST MAX_UPCOMING_BOOKINGS UPCOMING APPOINTMENTS PER ACCOUNT
--    (same as supabase_setup.sql, plus the limit marked NEW; rescheduling is not
--    affected, because the old booking stops being upcoming)
-- =====================================================================================

CREATE OR REPLACE FUNCTION public.book_appointment(p_service_id integer, p_date date, p_time time without time zone, p_classification_id bigint DEFAULT NULL)
RETURNS TABLE(appointment_id bigint, booking_reference character varying)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
SET timezone = 'Asia/Beirut'
AS $$
DECLARE
    v_cust customers%ROWTYPE;
    v_max  INT := setting_num('MAX_UPCOMING_BOOKINGS', 3)::INT;
BEGIN
    SELECT c.* INTO v_cust FROM customers c WHERE c.customer_id = my_customer_id();

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Please sign in to book an appointment.' USING ERRCODE = 'DRM04';
    END IF;

    -- NEW: limit on upcoming bookings for one account
    IF (SELECT count(*) FROM appointments a
         WHERE a.customer_id = v_cust.customer_id
           AND a.status_id = 1
           AND a.appointment_date + a.appointment_time > LOCALTIMESTAMP) >= v_max THEN
        RAISE EXCEPTION 'You already have % upcoming appointments. Please attend, cancel or reschedule one before booking another, or contact the clinic.', v_max
            USING ERRCODE = 'DRM11';
    END IF;

    -- the time must be one the calendar actually offers (hours, steps, lead time, free)
    IF NOT EXISTS (SELECT 1 FROM get_available_slots(p_service_id, p_date) s
                    WHERE s.start_time = p_time) THEN
        RAISE EXCEPTION 'That time is not available. Please choose another slot.'
            USING ERRCODE = 'DRM01';
    END IF;

    -- a skin analysis may only be attached by its own customer
    IF p_classification_id IS NOT NULL AND NOT EXISTS (
            SELECT 1 FROM ml_classifications m
              JOIN image_uploads i ON i.image_id = m.image_id
             WHERE m.classification_id = p_classification_id
               AND i.customer_id = v_cust.customer_id) THEN
        p_classification_id := NULL;
    END IF;

    RETURN QUERY
    SELECT b.appointment_id, b.booking_reference
      FROM create_booking(p_service_id, p_date, p_time,
                          v_cust.first_name, v_cust.last_name, v_cust.email, v_cust.phone_number,
                          p_classification_id::INT, 'N', v_cust.user_id::INT) b;
END;
$$;

REVOKE EXECUTE ON FUNCTION book_appointment(integer, date, time, bigint) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION book_appointment(integer, date, time, bigint) TO authenticated;


-- =====================================================================================
-- 3. SKIN ANALYSES LEFT TODAY FOR ONE ACCOUNT (asked by the model API only)
-- =====================================================================================

CREATE OR REPLACE FUNCTION public.analyses_left_today(p_auth_id uuid)
RETURNS integer
LANGUAGE sql STABLE
SECURITY DEFINER
SET search_path = public
SET timezone = 'Asia/Beirut'
AS $$
    SELECT GREATEST(setting_num('MAX_DAILY_ANALYSES', 10)::INT - count(i.image_id)::INT, 0)
      FROM users u
      JOIN customers c          ON c.user_id = u.user_id
      LEFT JOIN image_uploads i ON i.customer_id = c.customer_id
                               AND i.upload_datetime >= CURRENT_DATE
     WHERE u.auth_id = p_auth_id;
$$;

REVOKE EXECUTE ON FUNCTION analyses_left_today(uuid) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION analyses_left_today(uuid) TO service_role;


-- =====================================================================================
-- CHECK
-- =====================================================================================

SELECT setting_key, setting_value FROM system_settings
 WHERE setting_key IN ('MAX_UPCOMING_BOOKINGS', 'MAX_DAILY_ANALYSES')
 ORDER BY setting_key;

-- Staff logins and whether they are linked (an unlinked staff row can no longer be taken).
SELECT u.user_id, u.role_id, u.email, (u.auth_id IS NOT NULL) AS login_linked
  FROM users u
 WHERE u.role_id IN (1, 2)
 ORDER BY u.user_id;

-- NOTE: to link a staff login later (e.g. Pamela's own account at handover), the
-- project owner runs this in the SQL Editor, then Pamela signs up with that email:
--   UPDATE system_settings SET setting_value = 'her.email@example.com'
--    WHERE setting_key = 'STAFF_LINK_EMAIL';
-- The sign-up links her login to the staff row and empties the setting again.
