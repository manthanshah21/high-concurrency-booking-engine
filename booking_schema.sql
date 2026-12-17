-- BookMyShow-style theatre showtimes and seat booking schema.
-- Target: MySQL 8.0.16+ (CHECK constraints are enforced), InnoDB.

CREATE DATABASE IF NOT EXISTS booking_engine
  CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE booking_engine;

CREATE TABLE theatres (
  theatre_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  name VARCHAR(160) NOT NULL,
  timezone VARCHAR(64) NOT NULL,
  address_line VARCHAR(255) NOT NULL,
  city VARCHAR(100) NOT NULL,
  created_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
  PRIMARY KEY (theatre_id),
  KEY ix_theatres_city_name (city, name)
) ENGINE=InnoDB;

CREATE TABLE screens (
  screen_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  theatre_id BIGINT UNSIGNED NOT NULL,
  screen_name VARCHAR(80) NOT NULL,
  created_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
  PRIMARY KEY (screen_id),
  UNIQUE KEY uq_screens_theatre_name (theatre_id, screen_name),
  CONSTRAINT fk_screens_theatre FOREIGN KEY (theatre_id)
    REFERENCES theatres (theatre_id)
) ENGINE=InnoDB;

CREATE TABLE seats (
  seat_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  screen_id BIGINT UNSIGNED NOT NULL,
  row_label VARCHAR(8) NOT NULL,
  seat_number SMALLINT UNSIGNED NOT NULL,
  seat_type VARCHAR(24) NOT NULL DEFAULT 'STANDARD',
  PRIMARY KEY (seat_id),
  UNIQUE KEY uq_seats_screen_position (screen_id, row_label, seat_number),
  UNIQUE KEY uq_seats_screen_seat (screen_id, seat_id),
  CONSTRAINT fk_seats_screen FOREIGN KEY (screen_id)
    REFERENCES screens (screen_id),
  CONSTRAINT chk_seats_number CHECK (seat_number > 0)
) ENGINE=InnoDB;

CREATE TABLE movies (
  movie_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  title VARCHAR(200) NOT NULL,
  language VARCHAR(64) NOT NULL,
  duration_minutes SMALLINT UNSIGNED NOT NULL,
  certification VARCHAR(12) NULL,
  PRIMARY KEY (movie_id),
  KEY ix_movies_title (title),
  CONSTRAINT chk_movies_duration CHECK (duration_minutes > 0)
) ENGINE=InnoDB;

CREATE TABLE customers (
  customer_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  email VARCHAR(254) NOT NULL,
  full_name VARCHAR(160) NOT NULL,
  created_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
  PRIMARY KEY (customer_id),
  UNIQUE KEY uq_customers_email (email)
) ENGINE=InnoDB;

CREATE TABLE shows (
  show_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  screen_id BIGINT UNSIGNED NOT NULL,
  movie_id BIGINT UNSIGNED NOT NULL,
  starts_at DATETIME NOT NULL,
  ends_at DATETIME NOT NULL,
  booking_status ENUM('SCHEDULED','CANCELLED','COMPLETED') NOT NULL DEFAULT 'SCHEDULED',
  created_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
  PRIMARY KEY (show_id),
  UNIQUE KEY uq_shows_show_screen (show_id, screen_id),
  UNIQUE KEY uq_shows_screen_start (screen_id, starts_at),
  KEY ix_shows_screen_start_status (screen_id, starts_at, booking_status),
  KEY ix_shows_movie (movie_id),
  CONSTRAINT fk_shows_screen FOREIGN KEY (screen_id)
    REFERENCES screens (screen_id),
  CONSTRAINT fk_shows_movie FOREIGN KEY (movie_id)
    REFERENCES movies (movie_id),
  CONSTRAINT chk_shows_time CHECK (ends_at > starts_at)
) ENGINE=InnoDB;

-- One row per physical seat per show. This row is the authoritative
-- concurrency boundary: only one transaction can claim a seat row.
CREATE TABLE show_seats (
  show_id BIGINT UNSIGNED NOT NULL,
  screen_id BIGINT UNSIGNED NOT NULL,
  seat_id BIGINT UNSIGNED NOT NULL,
  seat_status ENUM('AVAILABLE','HELD','BOOKED') NOT NULL DEFAULT 'AVAILABLE',
  hold_token BINARY(16) NULL,
  hold_expires_at DATETIME(6) NULL,
  booking_id BIGINT UNSIGNED NULL,
  price DECIMAL(10,2) NOT NULL,
  updated_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6)
    ON UPDATE CURRENT_TIMESTAMP(6),
  PRIMARY KEY (show_id, seat_id),
  KEY ix_show_seats_expiry (seat_status, hold_expires_at),
  KEY ix_show_seats_booking (booking_id),
  CONSTRAINT fk_show_seats_show_screen FOREIGN KEY (show_id, screen_id)
    REFERENCES shows (show_id, screen_id),
  CONSTRAINT fk_show_seats_screen_seat FOREIGN KEY (screen_id, seat_id)
    REFERENCES seats (screen_id, seat_id),
  CONSTRAINT chk_show_seats_price CHECK (price >= 0),
  CONSTRAINT chk_show_seats_state CHECK (
    (seat_status = 'AVAILABLE' AND hold_token IS NULL
      AND hold_expires_at IS NULL AND booking_id IS NULL)
    OR (seat_status = 'HELD' AND hold_token IS NOT NULL
      AND hold_expires_at IS NOT NULL AND booking_id IS NOT NULL)
    OR (seat_status = 'BOOKED' AND hold_token IS NULL
      AND hold_expires_at IS NULL AND booking_id IS NOT NULL)
  )
) ENGINE=InnoDB;

CREATE TABLE bookings (
  booking_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  customer_id BIGINT UNSIGNED NOT NULL,
  show_id BIGINT UNSIGNED NOT NULL,
  hold_token BINARY(16) NOT NULL,
  booking_status ENUM('PENDING_PAYMENT','CONFIRMED','EXPIRED','CANCELLED','FAILED')
    NOT NULL DEFAULT 'PENDING_PAYMENT',
  total_amount DECIMAL(12,2) NOT NULL,
  currency CHAR(3) NOT NULL DEFAULT 'INR',
  hold_expires_at DATETIME(6) NOT NULL,
  created_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
  updated_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6)
    ON UPDATE CURRENT_TIMESTAMP(6),
  PRIMARY KEY (booking_id),
  UNIQUE KEY uq_bookings_hold_token (hold_token),
  UNIQUE KEY uq_bookings_booking_show (booking_id, show_id),
  KEY ix_bookings_customer_created (customer_id, created_at),
  KEY ix_bookings_expiry (booking_status, hold_expires_at),
  CONSTRAINT fk_bookings_show FOREIGN KEY (show_id)
    REFERENCES shows (show_id),
  CONSTRAINT fk_bookings_customer FOREIGN KEY (customer_id)
    REFERENCES customers (customer_id),
  CONSTRAINT chk_bookings_amount CHECK (total_amount >= 0)
) ENGINE=InnoDB;

ALTER TABLE show_seats
  ADD CONSTRAINT fk_show_seats_booking FOREIGN KEY (booking_id)
    REFERENCES bookings (booking_id);

CREATE TABLE booking_seats (
  booking_id BIGINT UNSIGNED NOT NULL,
  show_id BIGINT UNSIGNED NOT NULL,
  seat_id BIGINT UNSIGNED NOT NULL,
  unit_price DECIMAL(10,2) NOT NULL,
  PRIMARY KEY (booking_id, seat_id),
  CONSTRAINT fk_booking_seats_booking FOREIGN KEY (booking_id)
    REFERENCES bookings (booking_id),
  CONSTRAINT fk_booking_seats_booking_show FOREIGN KEY (booking_id, show_id)
    REFERENCES bookings (booking_id, show_id),
  CONSTRAINT fk_booking_seats_show_seat FOREIGN KEY (show_id, seat_id)
    REFERENCES show_seats (show_id, seat_id),
  CONSTRAINT chk_booking_seats_price CHECK (unit_price >= 0)
) ENGINE=InnoDB;

CREATE TABLE payments (
  payment_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  booking_id BIGINT UNSIGNED NOT NULL,
  provider VARCHAR(40) NOT NULL,
  provider_payment_id VARCHAR(128) NOT NULL,
  payment_status ENUM('INITIATED','AUTHORIZED','CAPTURED','FAILED','REFUNDED')
    NOT NULL DEFAULT 'INITIATED',
  amount DECIMAL(12,2) NOT NULL,
  currency CHAR(3) NOT NULL DEFAULT 'INR',
  created_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
  updated_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6)
    ON UPDATE CURRENT_TIMESTAMP(6),
  PRIMARY KEY (payment_id),
  UNIQUE KEY uq_payments_provider_payment (provider, provider_payment_id),
  KEY ix_payments_booking (booking_id),
  CONSTRAINT fk_payments_booking FOREIGN KEY (booking_id)
    REFERENCES bookings (booking_id),
  CONSTRAINT chk_payments_amount CHECK (amount >= 0)
) ENGINE=InnoDB;

CREATE TABLE payment_webhook_events (
  webhook_event_id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  provider VARCHAR(40) NOT NULL,
  provider_event_id VARCHAR(128) NOT NULL,
  payment_id BIGINT UNSIGNED NULL,
  event_type VARCHAR(80) NOT NULL,
  payload JSON NOT NULL,
  processing_status ENUM('RECEIVED','PROCESSED','FAILED') NOT NULL DEFAULT 'RECEIVED',
  received_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
  processed_at TIMESTAMP(6) NULL,
  PRIMARY KEY (webhook_event_id),
  UNIQUE KEY uq_webhook_provider_event (provider, provider_event_id),
  KEY ix_webhook_status_received (processing_status, received_at),
  CONSTRAINT fk_webhook_payment FOREIGN KEY (payment_id)
    REFERENCES payments (payment_id)
) ENGINE=InnoDB;

-- Sample catalogue and one scheduled show. The show seat inventory can be
-- populated from the screen's seats for each show (see INSERT...SELECT below).
INSERT INTO theatres (theatre_id, name, timezone, address_line, city) VALUES
  (1, 'PVR Orion Mall', 'Asia/Kolkata', 'Rajajinagar', 'Bengaluru');

INSERT INTO screens (screen_id, theatre_id, screen_name) VALUES
  (1, 1, 'Screen 1');

INSERT INTO seats (seat_id, screen_id, row_label, seat_number, seat_type) VALUES
  (1, 1, 'A', 1, 'PREMIUM'),
  (2, 1, 'A', 2, 'PREMIUM'),
  (3, 1, 'A', 3, 'STANDARD');

INSERT INTO movies (movie_id, title, language, duration_minutes, certification) VALUES
  (1, 'The Last Show', 'Hindi', 142, 'UA');

INSERT INTO customers (customer_id, email, full_name) VALUES
  (1, 'asha@example.com', 'Asha Rao');

INSERT INTO shows (show_id, screen_id, movie_id, starts_at, ends_at) VALUES
  (1, 1, 1, '2026-12-19 18:30:00', '2026-12-19 20:52:00');

INSERT INTO show_seats (show_id, screen_id, seat_id, price)
SELECT 1, 1, seat_id, CASE WHEN seat_type = 'PREMIUM' THEN 450.00 ELSE 300.00 END
FROM seats WHERE screen_id = 1;

-- P2: all scheduled shows at one theatre on one local calendar date.
-- Supply theatre ID and date as parameters. Theatre timezone should be used
-- by the application when mapping the user's requested day to stored local
-- DATETIME values. The half-open range can use ix_shows_screen_start_status.
-- Example parameters: theatre_id = 1, show_date = '2026-12-19'.
SELECT
  sh.show_id,
  m.title AS movie_title,
  m.language AS movie_language,
  sc.screen_name,
  sh.starts_at AS show_starts_at,
  sh.ends_at AS show_ends_at,
  TIME_FORMAT(sh.starts_at, '%h:%i %p') AS show_time
FROM shows AS sh
JOIN screens AS sc ON sc.screen_id = sh.screen_id
JOIN movies AS m ON m.movie_id = sh.movie_id
WHERE sc.theatre_id = 1
  AND sh.booking_status = 'SCHEDULED'
  AND sh.starts_at >= '2026-12-19 00:00:00'
  AND sh.starts_at <  '2026-12-20 00:00:00'
ORDER BY sh.starts_at, m.title;
