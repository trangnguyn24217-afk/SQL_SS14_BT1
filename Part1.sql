-- ============================================================
--  BÀI TẬP: SỰ CỐ GIAO DỊCH CHƯA HOÀN TẤT
--  File hoàn chỉnh: cấu trúc bảng + dữ liệu mẫu +
--                   thủ tục cũ (lỗi) + thủ tục mới (đã sửa) +
--                   kịch bản kiểm thử
-- ============================================================


-- ============================================================
-- PHẦN 0: RESET MÔI TRƯỜNG
-- ============================================================
DROP PROCEDURE IF EXISTS PayHospitalFee;
DROP TABLE IF EXISTS Patient_Invoices;
DROP TABLE IF EXISTS Wallets;


-- ============================================================
-- PHẦN 1: TẠO BẢNG
-- ============================================================

-- Bảng ví điện tử của bệnh nhân
CREATE TABLE Wallets (
    patient_id  INT            NOT NULL PRIMARY KEY,
    full_name   VARCHAR(100)   NOT NULL,
    balance     DECIMAL(18,2)  NOT NULL DEFAULT 0.00,
    updated_at  DATETIME       NOT NULL DEFAULT CURRENT_TIMESTAMP
                               ON UPDATE CURRENT_TIMESTAMP,
    CONSTRAINT chk_balance CHECK (balance >= 0)
);

-- Bảng công nợ / hóa đơn viện phí
CREATE TABLE Patient_Invoices (
    invoice_id   INT            NOT NULL AUTO_INCREMENT PRIMARY KEY,
    patient_id   INT            NOT NULL,
    description  VARCHAR(200)   NOT NULL DEFAULT 'Viện phí',
    total_due    DECIMAL(18,2)  NOT NULL DEFAULT 0.00,
    created_at   DATETIME       NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT chk_due CHECK (total_due >= 0),
    FOREIGN KEY (patient_id) REFERENCES Wallets(patient_id)
);


-- ============================================================
-- PHẦN 2: DỮ LIỆU MẪU
-- ============================================================

INSERT INTO Wallets (patient_id, full_name, balance) VALUES
(1, 'Nguyễn Văn An',   2000000.00),   -- Đủ tiền thanh toán
(2, 'Trần Thị Bình',    500000.00),   -- Vừa đủ thanh toán
(3, 'Lê Văn Cường',     100000.00);  -- Không đủ tiền (dùng để test lỗi)

INSERT INTO Patient_Invoices (patient_id, description, total_due) VALUES
(1, 'Phí phẫu thuật nội soi',   800000.00),
(2, 'Phí khám và xét nghiệm',   500000.00),
(3, 'Phí điều trị nội trú',     300000.00);


-- ============================================================
-- PHẦN 3A: THỦ TỤC CŨ — CÓ LỖI (để tái hiện sự cố)
-- Đoạn code KHÔNG có transaction → mất Atomicity
-- Chỉ dùng để minh họa lỗi, KHÔNG dùng trong production
-- ============================================================

DELIMITER //

CREATE PROCEDURE PayHospitalFee_BUGGY(
    IN p_patient_id INT,
    IN p_amount     DECIMAL(18,2)
)
BEGIN
    -- Bước 1: Trừ tiền trong ví
    UPDATE Wallets
       SET balance = balance - p_amount
     WHERE patient_id = p_patient_id;

    -- Giả lập sự cố hệ thống bất ngờ xảy ra tại đây
    SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Lỗi: Hệ thống gặp sự cố đột ngột!';

    -- Bước 2: Giảm trừ công nợ (lệnh này KHÔNG kịp chạy)
    UPDATE Patient_Invoices
       SET total_due = total_due - p_amount
     WHERE patient_id = p_patient_id;
END //

DELIMITER ;


-- ============================================================
-- PHẦN 3B: THỦ TỤC MỚI — ĐÃ SỬA (dùng trong production)
-- Bổ sung START TRANSACTION / COMMIT / ROLLBACK
-- ============================================================

DELIMITER //

CREATE PROCEDURE PayHospitalFee(
    IN p_patient_id INT,
    IN p_amount     DECIMAL(18,2)
)
BEGIN
    -- Biến lưu số dư sau khi trừ
    DECLARE v_balance_after DECIMAL(18,2);

    -- Bẫy mọi lỗi SQL → tự động ROLLBACK và thông báo
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Thanh toán thất bại. Toàn bộ giao dịch đã được hoàn tác.';
    END;

    -- Kiểm tra đầu vào hợp lệ
    IF p_amount <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Số tiền thanh toán phải lớn hơn 0.';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM Wallets WHERE patient_id = p_patient_id) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Không tìm thấy bệnh nhân trong hệ thống.';
    END IF;

    -- ── BẮT ĐẦU GIAO DỊCH ──────────────────────────────────
    START TRANSACTION;

        -- Bước 1: Trừ tiền trong ví (dùng FOR UPDATE để khóa dòng)
        SELECT balance - p_amount
          INTO v_balance_after
          FROM Wallets
         WHERE patient_id = p_patient_id
           FOR UPDATE;

        -- Kiểm tra số dư sau khi trừ
        IF v_balance_after < 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Số dư trong ví không đủ để thanh toán.';
        END IF;

        UPDATE Wallets
           SET balance = v_balance_after
         WHERE patient_id = p_patient_id;

        -- Bước 2: Giảm trừ công nợ
        UPDATE Patient_Invoices
           SET total_due = total_due - p_amount
         WHERE patient_id = p_patient_id
           AND total_due  >= p_amount;

        -- Nếu không có dòng nào được cập nhật → công nợ không đủ
        IF ROW_COUNT() = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Số tiền thanh toán vượt quá công nợ hiện tại.';
        END IF;

    -- ── XÁC NHẬN GIAO DỊCH ─────────────────────────────────
    COMMIT;

END //

DELIMITER ;


-- ============================================================
-- PHẦN 4A: TÁI HIỆN LỖI VỚI THỦ TỤC CŨ
-- ============================================================

-- Xem trạng thái ban đầu
SELECT 'TRƯỚC KHI GỌI THỦ TỤC LỖI' AS ghi_chu,
       w.patient_id, w.full_name, w.balance,
       i.total_due
  FROM Wallets w
  JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 1;

-- Gọi thủ tục lỗi (sẽ báo lỗi — bình thường)
CALL PayHospitalFee_BUGGY(1, 500000);

-- Kiểm tra sau sự cố: balance đã bị trừ, total_due KHÔNG giảm
SELECT 'SAU SỰ CỐ (thủ tục lỗi)' AS ghi_chu,
       w.patient_id, w.full_name, w.balance,
       i.total_due
  FROM Wallets w
  JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 1;
-- ↑ Đây là trạng thái KHÔNG nhất quán: tiền đã mất, nợ vẫn còn


-- Khôi phục dữ liệu bệnh nhân 1 về trạng thái gốc để kiểm thử tiếp
UPDATE Wallets         SET balance   = 2000000.00 WHERE patient_id = 1;
UPDATE Patient_Invoices SET total_due = 800000.00  WHERE patient_id = 1;


-- ============================================================
-- PHẦN 4B: KIỂM THỬ THỦ TỤC MỚI (đã sửa)
-- ============================================================

-- ── TEST 1: Thanh toán thành công bình thường ───────────────
SELECT '── TEST 1 TRƯỚC ──' AS ghi_chu,
       w.patient_id, w.full_name, w.balance, i.total_due
  FROM Wallets w JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 1;

CALL PayHospitalFee(1, 500000);

SELECT '── TEST 1 SAU ──' AS ghi_chu,
       w.patient_id, w.full_name, w.balance, i.total_due
  FROM Wallets w JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 1;
-- Kỳ vọng: balance = 1.500.000 | total_due = 300.000


-- ── TEST 2: Thanh toán vừa đủ số dư ────────────────────────
SELECT '── TEST 2 TRƯỚC ──' AS ghi_chu,
       w.patient_id, w.full_name, w.balance, i.total_due
  FROM Wallets w JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 2;

CALL PayHospitalFee(2, 500000);

SELECT '── TEST 2 SAU ──' AS ghi_chu,
       w.patient_id, w.full_name, w.balance, i.total_due
  FROM Wallets w JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 2;
-- Kỳ vọng: balance = 0 | total_due = 0


-- ── TEST 3: Không đủ tiền → phải ROLLBACK toàn bộ ──────────
SELECT '── TEST 3 TRƯỚC ──' AS ghi_chu,
       w.patient_id, w.full_name, w.balance, i.total_due
  FROM Wallets w JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 3;

CALL PayHospitalFee(3, 300000);   -- balance chỉ có 100.000, nợ 300.000

SELECT '── TEST 3 SAU ──' AS ghi_chu,
       w.patient_id, w.full_name, w.balance, i.total_due
  FROM Wallets w JOIN Patient_Invoices i USING (patient_id)
 WHERE w.patient_id = 3;
-- Kỳ vọng: CẢ HAI không thay đổi (ROLLBACK giữ nguyên dữ liệu)


-- ── TEST 4: Số tiền âm → bị từ chối ngay ──────────────────
CALL PayHospitalFee(1, -100000);
-- Kỳ vọng: báo lỗi "Số tiền thanh toán phải lớn hơn 0"


-- ── TEST 5: Bệnh nhân không tồn tại ────────────────────────
CALL PayHospitalFee(999, 100000);
-- Kỳ vọng: báo lỗi "Không tìm thấy bệnh nhân trong hệ thống"


-- ============================================================
-- PHẦN 5: KIỂM TRA TOÀN BỘ DỮ LIỆU SAU CÁC KIỂM THỬ
-- ============================================================

SELECT
    w.patient_id,
    w.full_name,
    w.balance            AS so_du_vi,
    i.total_due          AS cong_no_con_lai,
    CASE
        WHEN i.total_due = 0 THEN 'Đã thanh toán hết'
        ELSE 'Còn nợ'
    END                  AS trang_thai
FROM Wallets w
JOIN Patient_Invoices i USING (patient_id)
ORDER BY w.patient_id;

