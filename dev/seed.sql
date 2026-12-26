-- Seed data for DataArm's test database. Loaded once when the container is first created.
-- `make db-reset` reloads it.

-- Without this the mysql client in the container loads the file as latin1 and
-- stores every non-ASCII character double-encoded.
SET NAMES utf8mb4;
SET SESSION cte_max_recursion_depth = 1000000;

CREATE DATABASE dataarm_shop CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
CREATE DATABASE dataarm_empty;
USE dataarm_shop;

CREATE TABLE customers (
    id         BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    email      VARCHAR(255) NOT NULL,
    full_name  VARCHAR(255) NOT NULL,
    country    CHAR(2) NULL,
    created_at DATETIME(3) NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
    PRIMARY KEY (id),
    UNIQUE KEY uq_customers_email (email),
    KEY idx_customers_country (country)
) ENGINE=InnoDB COMMENT='People who buy things';

CREATE TABLE products (
    id       INT UNSIGNED NOT NULL AUTO_INCREMENT,
    sku      VARCHAR(32) NOT NULL,
    title    VARCHAR(255) NOT NULL,
    price    DECIMAL(10,2) NOT NULL,
    in_stock TINYINT(1) NOT NULL DEFAULT 1,
    PRIMARY KEY (id),
    UNIQUE KEY uq_products_sku (sku)
) ENGINE=InnoDB;

CREATE TABLE orders (
    id          BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    customer_id BIGINT UNSIGNED NOT NULL,
    product_id  INT UNSIGNED NOT NULL,
    quantity    INT NOT NULL DEFAULT 1,
    status      ENUM('PENDING','PAID','SHIPPED','CANCELLED') NOT NULL DEFAULT 'PENDING',
    note        TEXT NULL,
    placed_at   TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (id),
    KEY idx_orders_customer (customer_id, placed_at),
    CONSTRAINT fk_orders_customer FOREIGN KEY (customer_id) REFERENCES customers (id) ON DELETE CASCADE,
    CONSTRAINT fk_orders_product  FOREIGN KEY (product_id)  REFERENCES products (id)
) ENGINE=InnoDB;

-- Composite primary key, for testing row edits.
CREATE TABLE order_tags (
    order_id BIGINT UNSIGNED NOT NULL,
    tag      VARCHAR(40) NOT NULL,
    added_by VARCHAR(40) NULL,
    PRIMARY KEY (order_id, tag)
) ENGINE=InnoDB;

-- No primary key at all: must open read-only in the grid.
CREATE TABLE audit_log (
    happened_at DATETIME NOT NULL,
    message     VARCHAR(255) NOT NULL
) ENGINE=InnoDB;

-- One column of every type the grid must show without crashing.
CREATE TABLE all_types (
    id            INT NOT NULL AUTO_INCREMENT PRIMARY KEY,
    c_tinyint     TINYINT, c_utinyint TINYINT UNSIGNED, c_smallint SMALLINT, c_mediumint MEDIUMINT,
    c_int         INT, c_bigint BIGINT, c_ubigint BIGINT UNSIGNED,
    c_decimal     DECIMAL(30,10), c_float FLOAT, c_double DOUBLE, c_bit BIT(8), c_bool BOOLEAN,
    c_char        CHAR(10), c_varchar VARCHAR(255), c_tinytext TINYTEXT, c_text TEXT, c_longtext LONGTEXT,
    c_binary      BINARY(4), c_varbinary VARBINARY(16), c_blob BLOB,
    c_date        DATE, c_time TIME(3), c_datetime DATETIME(6), c_timestamp TIMESTAMP NULL, c_year YEAR,
    c_enum        ENUM('a','b','c'), c_set SET('x','y','z'), c_json JSON,
    c_point       POINT
) ENGINE=InnoDB;

INSERT INTO all_types VALUES
(1, -128, 255, -32768, 8388607, -2147483648, 9223372036854775807, 18446744073709551615,
 12345678901234567890.1234567890, 3.14, 2.718281828459045, b'10101010', TRUE,
 'char', 'héllo wörld', 'tiny', 'plain text', REPEAT('long ', 2000),
 x'DEADBEEF', x'00FF10', x'89504E470D0A1A0A',
 '2026-11-18', '13:45:10.123', '2026-11-18 13:45:10.123456', '2026-11-18 13:45:10', 2026,
 'b', 'x,z', '{"k": [1, 2, {"n": null}], "s": "日本語 🙂"}',
 ST_GeomFromText('POINT(1.5 2.5)')),
(2, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
 NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
(3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, b'0', FALSE,
 '', '', '', 'line one\nline two\ttabbed, with "quotes" and a comma', '',
 x'00000000', x'', x'',
 '1000-01-01', '-838:59:59.000', '1000-01-01 00:00:00.000000', '1970-01-01 00:00:01', 1901,
 'a', '', '[]', NULL);

INSERT INTO customers (email, full_name, country)
WITH RECURSIVE n AS (SELECT 1 AS i UNION ALL SELECT i + 1 FROM n WHERE i < 5000)
SELECT CONCAT('user', i, '@example.com'), CONCAT('Customer ', i),
       ELT(1 + (i % 5), 'IN', 'US', 'GB', 'DE', NULL)
FROM n;

INSERT INTO products (sku, title, price, in_stock)
WITH RECURSIVE n AS (SELECT 1 AS i UNION ALL SELECT i + 1 FROM n WHERE i < 200)
SELECT CONCAT('SKU-', LPAD(i, 5, '0')), CONCAT('Product ', i), ROUND(5 + (i * 7.31), 2), i % 7 <> 0
FROM n;

-- 300k rows: used for scroll smoothness, paging, export and cancel tests.
INSERT INTO orders (customer_id, product_id, quantity, status, note, placed_at)
WITH RECURSIVE n AS (SELECT 1 AS i UNION ALL SELECT i + 1 FROM n WHERE i < 300000)
SELECT 1 + (i % 5000), 1 + (i % 200), 1 + (i % 4),
       ELT(1 + (i % 4), 'PENDING', 'PAID', 'SHIPPED', 'CANCELLED'),
       IF(i % 10 = 0, NULL, CONCAT('note for order ', i)),
       TIMESTAMP('2024-01-01 00:00:00') + INTERVAL i MINUTE
FROM n;

INSERT INTO order_tags VALUES (1, 'gift', 'ops'), (1, 'rush', NULL), (2, 'gift', 'ops');
INSERT INTO audit_log VALUES (NOW(), 'seeded'), (NOW(), 'seeded again');

CREATE VIEW paid_orders AS
SELECT o.id, c.email, p.title, o.quantity, o.placed_at
FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.id = o.product_id
WHERE o.status = 'PAID';

DELIMITER //
CREATE PROCEDURE customer_order_count(IN cid BIGINT UNSIGNED)
BEGIN
    SELECT COUNT(*) AS orders FROM orders WHERE customer_id = cid;
END //
CREATE FUNCTION price_with_tax(p DECIMAL(10,2)) RETURNS DECIMAL(10,2) DETERMINISTIC
BEGIN
    RETURN ROUND(p * 1.18, 2);
END //
DELIMITER ;

-- A second login with no rights on dataarm_shop writes, for read-only and auth tests.
CREATE USER 'dataarm_ro'@'%' IDENTIFIED BY 'dataarm_ro_pw';
GRANT SELECT ON dataarm_shop.* TO 'dataarm_ro'@'%';

-- Fresh row estimates, so the sidebar's "~5K" style counts are realistic.
ANALYZE TABLE customers, products, orders, order_tags, audit_log, all_types;

-- Must be last: the healthcheck waits for this table.
CREATE TABLE seed_done (ok TINYINT NOT NULL);
INSERT INTO seed_done VALUES (1);
