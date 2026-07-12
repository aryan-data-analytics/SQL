-- =====================================================================
-- SaaS Billing & Subscriptions - Cleaning Script (MySQL 8+)
-- Cleans customers / billing_transactions from saas_billing_practice
-- Run this after the generator script.
--
-- What's getting fixed:
--   customers            -> name casing/spaces, email validity flag,
--                            country standardized to one spelling per country
--   billing_transactions -> invoice_date parsed from 6 text formats into
--                            a real DATE, amount parsed from messy text into
--                            DECIMAL, status/payment_method casing fixed,
--                            duplicate invoice_ids dropped (keep earliest),
--                            discount_pct converted to numeric, notes tidied
--
-- Output tables: customers_clean, billing_transactions_clean
-- =====================================================================

USE saas_billing_practice;

-- ---------------------------------------------------------------------
-- 1. CUSTOMERS
-- ---------------------------------------------------------------------
-- names only ever come in as "First Last" so splitting on the single
-- space and re-casing each half is enough here, don't need anything
-- fancier than that.

DROP TABLE IF EXISTS customers_clean;

CREATE TABLE customers_clean AS
SELECT
    customer_id,
    CONCAT(
        UPPER(LEFT(SUBSTRING_INDEX(TRIM(customer_name), ' ', 1), 1)),
        LOWER(SUBSTRING(SUBSTRING_INDEX(TRIM(customer_name), ' ', 1), 2)),
        ' ',
        UPPER(LEFT(SUBSTRING_INDEX(TRIM(customer_name), ' ', -1), 1)),
        LOWER(SUBSTRING(SUBSTRING_INDEX(TRIM(customer_name), ' ', -1), 2))
    ) AS customer_name,
    email,
    -- flag instead of trying to "fix" the email - can't guess what the
    -- real domain was supposed to be for the @mail ones
    CASE
        WHEN email IS NULL THEN 0
        WHEN email REGEXP '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}$' THEN 1
        ELSE 0
    END AS is_email_valid,
    CASE LOWER(TRIM(country))
        WHEN 'usa'            THEN 'United States'
        WHEN 'us'              THEN 'United States'
        WHEN 'united states'   THEN 'United States'
        WHEN 'u.s.a'           THEN 'United States'
        WHEN 'india'           THEN 'India'
        WHEN 'uk'              THEN 'United Kingdom'
        WHEN 'united kingdom'  THEN 'United Kingdom'
        ELSE TRIM(country)
    END AS country,
    signup_date
FROM customers;

ALTER TABLE customers_clean ADD PRIMARY KEY (customer_id);

-- ---------------------------------------------------------------------
-- 2. BILLING_TRANSACTIONS
-- ---------------------------------------------------------------------
-- doing this in two steps: first a staging CTE that parses everything,
-- then dedupe on invoice_id keeping the lowest row_id (the "original"
-- row, treating the later one as the injected duplicate)

DROP TABLE IF EXISTS billing_transactions_clean;

CREATE TABLE billing_transactions_clean AS
WITH parsed AS (
    SELECT
        row_id,
        invoice_id,
        customer_id,
        plan_id,

        -- invoice_date: 6 possible shapes, blank/NULL included.
        -- both '%Y/%m/%d' and '%m/%d/%Y' use '/', and both '%Y-%m-%d'
        -- and '%d-%m-%Y' use '-', so the year-first pattern is what
        -- tells them apart
        CASE
            WHEN invoice_date IS NULL OR TRIM(invoice_date) = '' THEN NULL
            WHEN invoice_date REGEXP '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'   THEN STR_TO_DATE(invoice_date, '%Y-%m-%d')
            WHEN invoice_date REGEXP '^[0-9]{4}/[0-9]{2}/[0-9]{2}$'   THEN STR_TO_DATE(invoice_date, '%Y/%m/%d')
            WHEN invoice_date REGEXP '^[0-9]{2}/[0-9]{2}/[0-9]{4}$'   THEN STR_TO_DATE(invoice_date, '%m/%d/%Y')
            WHEN invoice_date REGEXP '^[0-9]{2}-[0-9]{2}-[0-9]{4}$'   THEN STR_TO_DATE(invoice_date, '%d-%m-%Y')
            WHEN invoice_date REGEXP '^[0-9]{1,2} [A-Za-z]{3} [0-9]{4}$' THEN STR_TO_DATE(invoice_date, '%d %b %Y')
            ELSE NULL
        END AS invoice_date,

        -- amount: strip $ , and " USD", keep the minus sign for refunds
        CASE
            WHEN amount IS NULL OR TRIM(amount) = '' THEN NULL
            ELSE CAST(
                REPLACE(REPLACE(REPLACE(TRIM(amount), '$', ''), ',', ''), ' USD', '')
                AS DECIMAL(10,2)
            )
        END AS amount,

        -- status: casing all over the place + Cancelled/Canceled spelling.
        -- standardizing on "Cancelled" since that's the spelling used
        -- everywhere else downstream
        CASE LOWER(TRIM(status))
            WHEN 'active'    THEN 'Active'
            WHEN 'cancelled' THEN 'Cancelled'
            WHEN 'canceled'  THEN 'Cancelled'
            WHEN 'churned'   THEN 'Churned'
            WHEN 'trial'     THEN 'Trial'
            ELSE TRIM(status)
        END AS status,

        CASE LOWER(TRIM(payment_method))
            WHEN 'credit card'    THEN 'Credit Card'
            WHEN 'paypal'         THEN 'PayPal'
            WHEN 'bank transfer'  THEN 'Bank Transfer'
            ELSE TRIM(payment_method)
        END AS payment_method,

        CASE
            WHEN discount_pct IS NULL OR TRIM(discount_pct) = '' THEN NULL
            ELSE CAST(REPLACE(discount_pct, '%', '') AS DECIMAL(5,2))
        END AS discount_pct,

        -- notes: real content is basically just "duplicate entry?" or "N/A",
        -- everything else is NULL or whitespace junk - just trim it and
        -- turn "N/A" into a proper NULL
        CASE
            WHEN notes IS NULL THEN NULL
            WHEN TRIM(notes) = '' THEN NULL
            WHEN TRIM(notes) = 'N/A' THEN NULL
            ELSE TRIM(notes)
        END AS notes,

        ROW_NUMBER() OVER (PARTITION BY invoice_id ORDER BY row_id) AS invoice_occurrence
    FROM billing_transactions
)
SELECT
    row_id, invoice_id, customer_id, plan_id, invoice_date,
    amount, status, payment_method, discount_pct, notes
FROM parsed
WHERE invoice_occurrence = 1;   -- drops the ~2% duplicate invoice_ids

ALTER TABLE billing_transactions_clean ADD PRIMARY KEY (row_id);
ALTER TABLE billing_transactions_clean ADD KEY idx_customer (customer_id);
ALTER TABLE billing_transactions_clean ADD KEY idx_plan (plan_id);
ALTER TABLE billing_transactions_clean ADD KEY idx_invoice (invoice_id);

-- ---------------------------------------------------------------------
-- 3. Sanity checks - compare before/after
-- ---------------------------------------------------------------------
SELECT
    (SELECT COUNT(*) FROM billing_transactions)       AS raw_rows,
    (SELECT COUNT(*) FROM billing_transactions_clean) AS clean_rows,
    (SELECT COUNT(*) FROM billing_transactions) - (SELECT COUNT(*) FROM billing_transactions_clean) AS duplicates_dropped;

SELECT COUNT(*) AS still_null_dates  FROM billing_transactions_clean WHERE invoice_date IS NULL;
SELECT COUNT(*) AS still_null_amounts FROM billing_transactions_clean WHERE amount IS NULL;

SELECT status, COUNT(*) AS row_count
FROM billing_transactions_clean
GROUP BY status
ORDER BY row_count DESC;

SELECT country, COUNT(*) AS customer_count
FROM customers_clean
GROUP BY country
ORDER BY customer_count DESC;

SELECT COUNT(*) AS invalid_emails FROM customers_clean WHERE is_email_valid = 0 AND email IS NOT NULL;

-- ---------------------------------------------------------------------
-- 4. A few business numbers now that the data actually behaves
-- ---------------------------------------------------------------------

-- ARPU - only counting money actually collected (Active/Churned/Cancelled
-- all had a real invoice at some point, Trial usually didn't pay)
SELECT
    ROUND(SUM(amount) / COUNT(DISTINCT customer_id), 2) AS arpu
FROM billing_transactions_clean
WHERE amount > 0;

-- revenue by plan, joined against the clean fact table
SELECT
    p.plan_name,
    p.billing_cycle,
    COUNT(*) AS invoice_count,
    ROUND(SUM(b.amount), 2) AS total_revenue
FROM billing_transactions_clean b
JOIN plans p ON p.plan_id = b.plan_id
WHERE b.amount > 0
GROUP BY p.plan_name, p.billing_cycle
ORDER BY total_revenue DESC;

-- rough churn rate: customers with at least one Cancelled/Churned invoice
-- vs total customers who ever billed
SELECT
    ROUND(
        (SELECT COUNT(DISTINCT customer_id) FROM billing_transactions_clean WHERE status IN ('Cancelled','Churned'))
        / (SELECT COUNT(DISTINCT customer_id) FROM billing_transactions_clean) * 100
    , 2) AS churn_rate_pct;

-- monthly revenue trend
SELECT
    DATE_FORMAT(invoice_date, '%Y-%m') AS invoice_month,
    ROUND(SUM(amount), 2) AS revenue
FROM billing_transactions_clean
WHERE amount > 0 AND invoice_date IS NOT NULL
GROUP BY invoice_month
ORDER BY invoice_month;
