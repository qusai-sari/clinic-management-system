-- ============================================================================
-- Clinic Management System - Modification Procedures and Functions
-- File: modification_prosedures.sql
-- Database: Oracle 12.2 or later (the DDL uses identifiers longer than 30
--           bytes, e.g. trg_general_employee_disjoint_subtype)
-- ============================================================================
-- PURPOSE
--   Provides validated INSERT, UPDATE and DELETE operations for all 14 tables
--   of the Clinic Management System. Every table has six subprograms:
--
--       sp_Insert_<Table>   /  fn_Insert_<Table>
--       sp_Update_<Table>   /  fn_Update_<Table>
--       sp_Delete_<Table>   /  fn_Delete_<Table>
--
-- EXECUTION ORDER
--   Run 01_DDL_Clinic_Management_System.sql first (tables, sequences, triggers,
--   views), then run this file. The DDL procedure sp_Add_Employee is untouched.
--
-- CONVENTIONS
--   * Procedures do NOT COMMIT. Transaction control (COMMIT / ROLLBACK) belongs
--     to the caller, so several operations (e.g. Employee + subtype, or a
--     Prescription + its medicine lines) can be committed atomically.
--   * Procedures return generated keys through an OUT parameter.
--   * Functions wrap the procedures and return a NUMBER:
--       - Insert functions : the new primary key. For the two composite-key
--                            tables (Prescription_Medicines, Invoice_Services)
--                            they return 1 to indicate success.
--       - Update functions : 1 when the row was updated.
--       - Delete functions : number of rows physically removed. 1 = hard
--                            delete; 0 = the row was de-activated (soft
--                            delete) because historical rows reference it.
--     Because these functions perform DML they are meant to be called from
--     PL/SQL only; they cannot be used inside a SQL SELECT/INSERT/UPDATE
--     statement (ORA-14551).
--   * All text parameters are trimmed. Optional empty strings become NULL.
--   * Optional columns are passed explicitly as NULL (no default parameter
--     values are used on procedures, so every argument is always clear).
--   * Constraints and triggers from the DDL remain the last line of defence.
--     These routines add early, user-friendly validation and enforce
--     cross-table rules that the existing triggers cannot cover (for example
--     changing an appointment date after children exist, or shrinking an
--     invoice below the amount already paid).
--
-- VALIDATION IMPLEMENTED (derived from System Analysis, Schema, DDL triggers)
--   * Required fields, column lengths, controlled domains, numeric ranges.
--   * Unique values: Roles.Role_Name, Services.Service_Name, Employees.Phone,
--     Doctors.License_Number, Medical_Records.Appointment_ID,
--     Invoices.Appointment_ID and the composite associative keys; plus
--     case-insensitive duplicate checks for Roles, Services, Doctors.License,
--     Medicines (Name + Dosage_Form + Strength) and Employees.Phone.
--   * Referential integrity: every referenced row must exist before use.
--   * Active status: new appointments need an Active doctor; prescriptions
--     need Active medicines; invoices need Active services; payments must be
--     recorded by an Active general employee.
--   * Total + disjoint employee specialization: an employee has exactly one
--     subtype (Doctors or General_Employees), and deleting a subtype also
--     removes the untyped employee. sp_Insert_Employee inserts only the
--     supertype - call sp_Insert_Doctor or sp_Insert_General_Employee in the
--     same transaction to complete the employee.
--   * Date rules: Date_of_Birth and Hire_Date cannot be in the future;
--     Record_Date / Prescription_Date / Issue_Date >= Appointment_Date;
--     Payment_Date >= Invoice.Issue_Date. Updating an Appointment_Date or an
--     Issue_Date is also checked against existing child rows.
--   * Appointment state: Cancelled blocks medical record / prescription /
--     invoice; No-show blocks medical record / prescription (invoice allowed
--     for a no-show fee, as in the DDL trigger). An appointment with children
--     cannot be reverted to Scheduled.
--   * A prescription must keep at least one medicine line when a line is
--     updated/removed (removing the last line is rejected).
--   * Payments can never exceed the invoice total, cumulatively. This is also
--     enforced when a payment is edited and when an invoice line is edited or
--     deleted (the invoice total must stay >= recorded payments).
--   * Delete policy:
--       - Patients, Medicines, Services: de-activated (Status='Inactive') when
--         referenced by history; hard deleted when unreferenced.
--       - Employees / Doctors / General_Employees: de-activated when referenced
--         by appointments or payments; otherwise subtype + employee are hard
--         deleted.
--       - Roles: cannot be deleted while general employees use them.
--       - Appointments and Invoices: cascade to their dependent rows in the
--         same transaction (per the project's 06_UPDATE_DELETE_Examples.sql).
--       - Medical_Records, Prescriptions, Prescription_Medicines,
--         Invoice_Services, Payments: hard deleted after validation.
--
-- ERROR CODES (RAISE_APPLICATION_ERROR, -21xxx range; the DDL triggers use
-- -20000..-20022)
--   -21000 required value / NULL not allowed
--   -21001 value too long
--   -21002 invalid controlled-domain value
--   -21003 referenced row does not exist
--   -21004 duplicate value / row already exists
--   -21005 operation blocked because dependent rows exist
--   -21006 numeric value out of range / invalid
--   -21007 invalid phone format
--   -21008 invalid date (future Date_of_Birth / Hire_Date)
--   -21009 employee subtype rule violated
--   -21020 doctor is not active
--   -21021 medicine is not active
--   -21022 service is not active
--   -21023 employee is not an active general employee
--   -21024 appointment status does not allow this operation
--   -21025 date is inconsistent with a related date
--   -21030 payment would exceed the invoice total
--   -21031 prescription must contain at least one medicine
--   -21032 invoice total would fall below the recorded payments
-- ============================================================================


-- ============================================================================
-- SECTION 0: SHARED VALIDATION / LOOKUP HELPERS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- fn_Require_Text: trims, rejects NULL/blank, enforces maximum length.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Require_Text (
    p_Value   IN VARCHAR2,
    p_Field   IN VARCHAR2,
    p_Max_Len IN NUMBER
) RETURN VARCHAR2 AS
    v_Value VARCHAR2(4000) := TRIM(p_Value);
BEGIN
    IF v_Value IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, p_Field || ' is required and cannot be blank');
    END IF;
    IF LENGTH(v_Value) > p_Max_Len THEN
        RAISE_APPLICATION_ERROR(-21001, p_Field || ' must not exceed ' || p_Max_Len || ' characters');
    END IF;
    RETURN v_Value;
END fn_Require_Text;
/

-- ----------------------------------------------------------------------------
-- fn_Optional_Text: trims, converts blank to NULL, enforces maximum length.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Optional_Text (
    p_Value   IN VARCHAR2,
    p_Field   IN VARCHAR2,
    p_Max_Len IN NUMBER
) RETURN VARCHAR2 AS
    v_Value VARCHAR2(4000) := TRIM(p_Value);
BEGIN
    IF v_Value IS NULL THEN
        RETURN NULL;
    END IF;
    IF LENGTH(v_Value) > p_Max_Len THEN
        RAISE_APPLICATION_ERROR(-21001, p_Field || ' must not exceed ' || p_Max_Len || ' characters');
    END IF;
    RETURN v_Value;
END fn_Optional_Text;
/

-- ----------------------------------------------------------------------------
-- fn_Require_Domain: validates a value against a comma-separated domain.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Require_Domain (
    p_Value   IN VARCHAR2,
    p_Field   IN VARCHAR2,
    p_Allowed IN VARCHAR2
) RETURN VARCHAR2 AS
    v_Value VARCHAR2(4000) := TRIM(p_Value);
BEGIN
    IF v_Value IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, p_Field || ' is required');
    END IF;
    IF INSTR(',' || p_Allowed || ',', ',' || v_Value || ',') = 0 THEN
        RAISE_APPLICATION_ERROR(-21002,
            p_Field || ' has invalid value ''' || v_Value || '''. Allowed values: ' || p_Allowed);
    END IF;
    RETURN v_Value;
END fn_Require_Domain;
/

-- ----------------------------------------------------------------------------
-- fn_Require_Phone: required, trimmed, 7-20 characters, digits with optional
-- leading + and the usual separators (space, hyphen, parentheses).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Require_Phone (
    p_Phone IN VARCHAR2,
    p_Field IN VARCHAR2
) RETURN VARCHAR2 AS
    v_Phone VARCHAR2(20);
BEGIN
    v_Phone := fn_Require_Text(p_Phone, p_Field, 20);
    IF NOT REGEXP_LIKE(v_Phone, '^\+?[0-9() -]{7,20}$') THEN
        RAISE_APPLICATION_ERROR(-21007,
            p_Field || ' must contain 7-20 digits and may only use digits, spaces, +, -, ( and )');
    END IF;
    RETURN v_Phone;
END fn_Require_Phone;
/


-- ----------------------------------------------------------------------------
-- Existence helpers (return 1 = exists, 0 = does not exist)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Patient_Exists (p_Patient_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Patient_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Patients WHERE Patient_ID = p_Patient_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Patient_Exists;
/

CREATE OR REPLACE FUNCTION fn_Role_Exists (p_Role_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Role_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Roles WHERE Role_ID = p_Role_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Role_Exists;
/

CREATE OR REPLACE FUNCTION fn_Employee_Exists (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Employee_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Employees WHERE Employee_ID = p_Employee_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Employee_Exists;
/

CREATE OR REPLACE FUNCTION fn_Doctor_Exists (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Employee_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Doctors WHERE Employee_ID = p_Employee_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Doctor_Exists;
/

CREATE OR REPLACE FUNCTION fn_Doctor_Is_Active (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Employee_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count
    FROM Doctors d
    JOIN Employees e ON e.Employee_ID = d.Employee_ID
    WHERE d.Employee_ID = p_Employee_ID
      AND e.Status = 'Active';
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Doctor_Is_Active;
/

CREATE OR REPLACE FUNCTION fn_General_Employee_Exists (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Employee_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM General_Employees WHERE Employee_ID = p_Employee_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_General_Employee_Exists;
/

CREATE OR REPLACE FUNCTION fn_General_Employee_Is_Active (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Employee_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count
    FROM General_Employees ge
    JOIN Employees e ON e.Employee_ID = ge.Employee_ID
    WHERE ge.Employee_ID = p_Employee_ID
      AND e.Status = 'Active';
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_General_Employee_Is_Active;
/

CREATE OR REPLACE FUNCTION fn_Medicine_Exists (p_Medicine_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Medicine_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Medicines WHERE Medicine_ID = p_Medicine_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Medicine_Exists;
/

CREATE OR REPLACE FUNCTION fn_Medicine_Is_Active (p_Medicine_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Medicine_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Medicines WHERE Medicine_ID = p_Medicine_ID AND Status = 'Active';
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Medicine_Is_Active;
/

CREATE OR REPLACE FUNCTION fn_Service_Exists (p_Service_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Service_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Services WHERE Service_ID = p_Service_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Service_Exists;
/

CREATE OR REPLACE FUNCTION fn_Service_Is_Active (p_Service_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Service_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Services WHERE Service_ID = p_Service_ID AND Status = 'Active';
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Service_Is_Active;
/

CREATE OR REPLACE FUNCTION fn_Appointment_Exists (p_Appointment_ID IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Appointment_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Appointments WHERE Appointment_ID = p_Appointment_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Appointment_Exists;
/

CREATE OR REPLACE FUNCTION fn_Medical_Record_Exists (p_Record_No IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Record_No IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Medical_Records WHERE Record_No = p_Record_No;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Medical_Record_Exists;
/

CREATE OR REPLACE FUNCTION fn_Prescription_Exists (p_Prescription_No IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Prescription_No IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Prescriptions WHERE Prescription_No = p_Prescription_No;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Prescription_Exists;
/

CREATE OR REPLACE FUNCTION fn_Prescription_Medicine_Exists (
    p_Prescription_No IN NUMBER,
    p_Medicine_ID     IN NUMBER
) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Prescription_No IS NULL OR p_Medicine_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count
    FROM Prescription_Medicines
    WHERE Prescription_No = p_Prescription_No
      AND Medicine_ID = p_Medicine_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Prescription_Medicine_Exists;
/

CREATE OR REPLACE FUNCTION fn_Invoice_Exists (p_Invoice_No IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Invoice_No IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Invoices WHERE Invoice_No = p_Invoice_No;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Invoice_Exists;
/

CREATE OR REPLACE FUNCTION fn_Invoice_Service_Exists (
    p_Invoice_No IN NUMBER,
    p_Service_ID IN NUMBER
) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Invoice_No IS NULL OR p_Service_ID IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count
    FROM Invoice_Services
    WHERE Invoice_No = p_Invoice_No
      AND Service_ID = p_Service_ID;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Invoice_Service_Exists;
/

CREATE OR REPLACE FUNCTION fn_Payment_Exists (p_Payment_No IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    IF p_Payment_No IS NULL THEN RETURN 0; END IF;
    SELECT COUNT(*) INTO v_Count FROM Payments WHERE Payment_No = p_Payment_No;
    RETURN CASE WHEN v_Count > 0 THEN 1 ELSE 0 END;
END fn_Payment_Exists;
/


-- ----------------------------------------------------------------------------
-- Derived-value helpers (the same formulas as vw_Invoice_Total)
-- ----------------------------------------------------------------------------

-- Sum of invoice lines: SUM(Quantity * Unit_Price); 0 when there are no lines.
CREATE OR REPLACE FUNCTION fn_Invoice_Total (p_Invoice_No IN NUMBER) RETURN NUMBER AS
    v_Total NUMBER;
BEGIN
    SELECT NVL(SUM(Quantity * Unit_Price), 0)
    INTO v_Total
    FROM Invoice_Services
    WHERE Invoice_No = p_Invoice_No;
    RETURN v_Total;
END fn_Invoice_Total;
/

-- Sum of payments for an invoice, optionally excluding one payment (the row
-- being updated) so a payment is never counted against itself.
CREATE OR REPLACE FUNCTION fn_Invoice_Paid (
    p_Invoice_No         IN NUMBER,
    p_Exclude_Payment_No IN NUMBER DEFAULT NULL
) RETURN NUMBER AS
    v_Paid NUMBER;
BEGIN
    SELECT NVL(SUM(Amount_Paid), 0)
    INTO v_Paid
    FROM Payments
    WHERE Invoice_No = p_Invoice_No
      AND (p_Exclude_Payment_No IS NULL OR Payment_No <> p_Exclude_Payment_No);
    RETURN v_Paid;
END fn_Invoice_Paid;
/

-- Number of medicine lines attached to a prescription.
CREATE OR REPLACE FUNCTION fn_Prescription_Medicine_Count (p_Prescription_No IN NUMBER) RETURN NUMBER AS
    v_Count NUMBER;
BEGIN
    SELECT COUNT(*)
    INTO v_Count
    FROM Prescription_Medicines
    WHERE Prescription_No = p_Prescription_No;
    RETURN v_Count;
END fn_Prescription_Medicine_Count;
/


-- ============================================================================
-- 1. PATIENTS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Patient: registers a new patient (Patient_ID auto-generated).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Patient (
    p_First_Name    IN  VARCHAR2,
    p_Middle_Name   IN  VARCHAR2,
    p_Last_Name     IN  VARCHAR2,
    p_Date_of_Birth IN  DATE,
    p_Gender        IN  VARCHAR2,
    p_Phone         IN  VARCHAR2,
    p_City          IN  VARCHAR2,
    p_Street        IN  VARCHAR2,
    p_Neighborhood  IN  VARCHAR2,
    p_Status        IN  VARCHAR2,
    p_Patient_ID    OUT NUMBER
) AS
    v_First_Name   VARCHAR2(50);
    v_Middle_Name  VARCHAR2(50);
    v_Last_Name    VARCHAR2(50);
    v_Gender       VARCHAR2(10);
    v_Phone        VARCHAR2(20);
    v_City         VARCHAR2(50);
    v_Street       VARCHAR2(100);
    v_Neighborhood VARCHAR2(50);
    v_Status       VARCHAR2(20);
    v_ID           NUMBER;
BEGIN
    v_First_Name   := fn_Require_Text(p_First_Name, 'First_Name', 50);
    v_Middle_Name  := fn_Require_Text(p_Middle_Name, 'Middle_Name', 50);
    v_Last_Name    := fn_Require_Text(p_Last_Name, 'Last_Name', 50);

    IF p_Date_of_Birth IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Date_of_Birth is required');
    END IF;
    IF p_Date_of_Birth > SYSDATE THEN
        RAISE_APPLICATION_ERROR(-21008, 'Date_of_Birth cannot be in the future');
    END IF;

    v_Gender       := fn_Require_Domain(p_Gender, 'Gender', 'Male,Female');
    v_Phone        := fn_Require_Phone(p_Phone, 'Phone');
    v_City         := fn_Require_Text(p_City, 'City', 50);
    v_Street       := fn_Optional_Text(p_Street, 'Street', 100);
    v_Neighborhood := fn_Optional_Text(p_Neighborhood, 'Neighborhood', 50);
    v_Status       := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    v_ID := seq_patient_id.NEXTVAL;

    INSERT INTO Patients (
        Patient_ID, First_Name, Middle_Name, Last_Name, Date_of_Birth,
        Gender, Phone, City, Street, Neighborhood, Status
    ) VALUES (
        v_ID, v_First_Name, v_Middle_Name, v_Last_Name, p_Date_of_Birth,
        v_Gender, v_Phone, v_City, v_Street, v_Neighborhood, v_Status
    );

    p_Patient_ID := v_ID;
END sp_Insert_Patient;
/

-- ----------------------------------------------------------------------------
-- fn_Insert_Patient: returns the new Patient_ID.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Insert_Patient (
    p_First_Name    IN VARCHAR2,
    p_Middle_Name   IN VARCHAR2,
    p_Last_Name     IN VARCHAR2,
    p_Date_of_Birth IN DATE,
    p_Gender        IN VARCHAR2,
    p_Phone         IN VARCHAR2,
    p_City          IN VARCHAR2,
    p_Street        IN VARCHAR2,
    p_Neighborhood  IN VARCHAR2,
    p_Status        IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Patient(
        p_First_Name, p_Middle_Name, p_Last_Name, p_Date_of_Birth, p_Gender,
        p_Phone, p_City, p_Street, p_Neighborhood, p_Status, v_ID
    );
    RETURN v_ID;
END fn_Insert_Patient;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Patient: replaces the mutable patient details.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Patient (
    p_Patient_ID    IN NUMBER,
    p_First_Name    IN VARCHAR2,
    p_Middle_Name   IN VARCHAR2,
    p_Last_Name     IN VARCHAR2,
    p_Date_of_Birth IN DATE,
    p_Gender        IN VARCHAR2,
    p_Phone         IN VARCHAR2,
    p_City          IN VARCHAR2,
    p_Street        IN VARCHAR2,
    p_Neighborhood  IN VARCHAR2,
    p_Status        IN VARCHAR2
) AS
    v_First_Name   VARCHAR2(50);
    v_Middle_Name  VARCHAR2(50);
    v_Last_Name    VARCHAR2(50);
    v_Gender       VARCHAR2(10);
    v_Phone        VARCHAR2(20);
    v_City         VARCHAR2(50);
    v_Street       VARCHAR2(100);
    v_Neighborhood VARCHAR2(50);
    v_Status       VARCHAR2(20);
BEGIN
    IF fn_Patient_Exists(p_Patient_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Patient ' || p_Patient_ID || ' does not exist');
    END IF;

    v_First_Name   := fn_Require_Text(p_First_Name, 'First_Name', 50);
    v_Middle_Name  := fn_Require_Text(p_Middle_Name, 'Middle_Name', 50);
    v_Last_Name    := fn_Require_Text(p_Last_Name, 'Last_Name', 50);

    IF p_Date_of_Birth IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Date_of_Birth is required');
    END IF;
    IF p_Date_of_Birth > SYSDATE THEN
        RAISE_APPLICATION_ERROR(-21008, 'Date_of_Birth cannot be in the future');
    END IF;

    v_Gender       := fn_Require_Domain(p_Gender, 'Gender', 'Male,Female');
    v_Phone        := fn_Require_Phone(p_Phone, 'Phone');
    v_City         := fn_Require_Text(p_City, 'City', 50);
    v_Street       := fn_Optional_Text(p_Street, 'Street', 100);
    v_Neighborhood := fn_Optional_Text(p_Neighborhood, 'Neighborhood', 50);
    v_Status       := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    UPDATE Patients
    SET First_Name    = v_First_Name,
        Middle_Name   = v_Middle_Name,
        Last_Name     = v_Last_Name,
        Date_of_Birth = p_Date_of_Birth,
        Gender        = v_Gender,
        Phone         = v_Phone,
        City          = v_City,
        Street        = v_Street,
        Neighborhood  = v_Neighborhood,
        Status        = v_Status
    WHERE Patient_ID = p_Patient_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Patient ' || p_Patient_ID || ' does not exist');
    END IF;
END sp_Update_Patient;
/

-- ----------------------------------------------------------------------------
-- fn_Update_Patient: returns 1 when updated.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Update_Patient (
    p_Patient_ID    IN NUMBER,
    p_First_Name    IN VARCHAR2,
    p_Middle_Name   IN VARCHAR2,
    p_Last_Name     IN VARCHAR2,
    p_Date_of_Birth IN DATE,
    p_Gender        IN VARCHAR2,
    p_Phone         IN VARCHAR2,
    p_City          IN VARCHAR2,
    p_Street        IN VARCHAR2,
    p_Neighborhood  IN VARCHAR2,
    p_Status        IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Patient(
        p_Patient_ID, p_First_Name, p_Middle_Name, p_Last_Name, p_Date_of_Birth,
        p_Gender, p_Phone, p_City, p_Street, p_Neighborhood, p_Status
    );
    RETURN 1;
END fn_Update_Patient;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Patient:
--   * patient has appointments -> soft delete (Status = 'Inactive'), so the
--     clinical/financial history stays intact;
--   * patient has no appointments -> hard delete.
-- p_Action returns 'Deactivated' or 'Deleted'.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Patient (
    p_Patient_ID IN  NUMBER,
    p_Action     OUT VARCHAR2
) AS
    v_Count NUMBER;
BEGIN
    IF fn_Patient_Exists(p_Patient_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Patient ' || p_Patient_ID || ' does not exist');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Appointments
    WHERE Patient_ID = p_Patient_ID;

    IF v_Count > 0 THEN
        UPDATE Patients SET Status = 'Inactive' WHERE Patient_ID = p_Patient_ID;
        p_Action := 'Deactivated';
    ELSE
        DELETE FROM Patients WHERE Patient_ID = p_Patient_ID;
        p_Action := 'Deleted';
    END IF;
END sp_Delete_Patient;
/

-- ----------------------------------------------------------------------------
-- fn_Delete_Patient: returns 1 (hard deleted) or 0 (deactivated).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_Delete_Patient (p_Patient_ID IN NUMBER) RETURN NUMBER AS
    v_Action VARCHAR2(20);
BEGIN
    sp_Delete_Patient(p_Patient_ID, v_Action);
    RETURN CASE WHEN v_Action = 'Deleted' THEN 1 ELSE 0 END;
END fn_Delete_Patient;
/


-- ============================================================================
-- 2. ROLES
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Role: Role_Name must be unique (case-insensitive).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Role (
    p_Role_Name   IN  VARCHAR2,
    p_Description IN  VARCHAR2,
    p_Role_ID     OUT NUMBER
) AS
    v_Role_Name   VARCHAR2(50);
    v_Description VARCHAR2(200);
    v_Count       NUMBER;
    v_ID          NUMBER;
BEGIN
    v_Role_Name   := fn_Require_Text(p_Role_Name, 'Role_Name', 50);
    v_Description := fn_Optional_Text(p_Description, 'Description', 200);

    SELECT COUNT(*) INTO v_Count
    FROM Roles
    WHERE UPPER(Role_Name) = UPPER(v_Role_Name);

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'Role ''' || v_Role_Name || ''' already exists');
    END IF;

    v_ID := seq_role_id.NEXTVAL;

    INSERT INTO Roles (Role_ID, Role_Name, Description)
    VALUES (v_ID, v_Role_Name, v_Description);

    p_Role_ID := v_ID;
END sp_Insert_Role;
/

CREATE OR REPLACE FUNCTION fn_Insert_Role (
    p_Role_Name   IN VARCHAR2,
    p_Description IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Role(p_Role_Name, p_Description, v_ID);
    RETURN v_ID;
END fn_Insert_Role;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Role: name stays unique, excluding the row being updated.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Role (
    p_Role_ID     IN NUMBER,
    p_Role_Name   IN VARCHAR2,
    p_Description IN VARCHAR2
) AS
    v_Role_Name   VARCHAR2(50);
    v_Description VARCHAR2(200);
    v_Count       NUMBER;
BEGIN
    IF fn_Role_Exists(p_Role_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Role ' || p_Role_ID || ' does not exist');
    END IF;

    v_Role_Name   := fn_Require_Text(p_Role_Name, 'Role_Name', 50);
    v_Description := fn_Optional_Text(p_Description, 'Description', 200);

    SELECT COUNT(*) INTO v_Count
    FROM Roles
    WHERE UPPER(Role_Name) = UPPER(v_Role_Name)
      AND Role_ID <> p_Role_ID;

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'Role ''' || v_Role_Name || ''' already exists');
    END IF;

    UPDATE Roles
    SET Role_Name   = v_Role_Name,
        Description = v_Description
    WHERE Role_ID = p_Role_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Role ' || p_Role_ID || ' does not exist');
    END IF;
END sp_Update_Role;
/

CREATE OR REPLACE FUNCTION fn_Update_Role (
    p_Role_ID     IN NUMBER,
    p_Role_Name   IN VARCHAR2,
    p_Description IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Role(p_Role_ID, p_Role_Name, p_Description);
    RETURN 1;
END fn_Update_Role;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Role: blocked while General_Employees reference the role
-- (a role has no Status column, so it cannot be soft deleted).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Role (
    p_Role_ID IN NUMBER
) AS
    v_Count NUMBER;
BEGIN
    IF fn_Role_Exists(p_Role_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Role ' || p_Role_ID || ' does not exist');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM General_Employees
    WHERE Role_ID = p_Role_ID;

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21005,
            'Cannot delete role ' || p_Role_ID || ': ' || v_Count ||
            ' general employee(s) still use it. Reassign them first.');
    END IF;

    DELETE FROM Roles WHERE Role_ID = p_Role_ID;
END sp_Delete_Role;
/

CREATE OR REPLACE FUNCTION fn_Delete_Role (p_Role_ID IN NUMBER) RETURN NUMBER AS
BEGIN
    sp_Delete_Role(p_Role_ID);
    RETURN 1;
END fn_Delete_Role;
/


-- ============================================================================
-- 3. EMPLOYEES (supertype)
-- ============================================================================
-- NOTE: Employees is the supertype of Doctors / General_Employees with TOTAL
-- specialization. sp_Insert_Employee inserts the supertype row only; in the
-- SAME transaction the caller must call sp_Insert_Doctor or
-- sp_Insert_General_Employee with the returned Employee_ID. No COMMIT happens
-- here, so the pair can be committed atomically.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Employee: Phone must be unique (case-insensitive trim).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Employee (
    p_First_Name   IN  VARCHAR2,
    p_Middle_Name  IN  VARCHAR2,
    p_Last_Name    IN  VARCHAR2,
    p_Phone        IN  VARCHAR2,
    p_City         IN  VARCHAR2,
    p_Street       IN  VARCHAR2,
    p_Neighborhood IN  VARCHAR2,
    p_Salary       IN  NUMBER,
    p_Hire_Date    IN  DATE,
    p_Status       IN  VARCHAR2,
    p_Employee_ID  OUT NUMBER
) AS
    v_First_Name   VARCHAR2(50);
    v_Middle_Name  VARCHAR2(50);
    v_Last_Name    VARCHAR2(50);
    v_Phone        VARCHAR2(20);
    v_City         VARCHAR2(50);
    v_Street       VARCHAR2(100);
    v_Neighborhood VARCHAR2(50);
    v_Status       VARCHAR2(20);
    v_Count        NUMBER;
    v_ID           NUMBER;
BEGIN
    v_First_Name   := fn_Require_Text(p_First_Name, 'First_Name', 50);
    v_Middle_Name  := fn_Require_Text(p_Middle_Name, 'Middle_Name', 50);
    v_Last_Name    := fn_Require_Text(p_Last_Name, 'Last_Name', 50);
    v_Phone        := fn_Require_Phone(p_Phone, 'Phone');
    v_City         := fn_Require_Text(p_City, 'City', 50);
    v_Street       := fn_Optional_Text(p_Street, 'Street', 100);
    v_Neighborhood := fn_Optional_Text(p_Neighborhood, 'Neighborhood', 50);

    IF p_Salary IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Salary is required');
    END IF;
    IF p_Salary <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Salary must be greater than 0');
    END IF;

    IF p_Hire_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Hire_Date is required');
    END IF;
    IF p_Hire_Date > SYSDATE THEN
        RAISE_APPLICATION_ERROR(-21008, 'Hire_Date cannot be in the future');
    END IF;

    v_Status := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    SELECT COUNT(*) INTO v_Count
    FROM Employees
    WHERE Phone = v_Phone;

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'Phone ''' || v_Phone || ''' is already used by another employee');
    END IF;

    v_ID := seq_employee_id.NEXTVAL;

    INSERT INTO Employees (
        Employee_ID, First_Name, Middle_Name, Last_Name, Phone, City,
        Street, Neighborhood, Salary, Hire_Date, Status
    ) VALUES (
        v_ID, v_First_Name, v_Middle_Name, v_Last_Name, v_Phone, v_City,
        v_Street, v_Neighborhood, p_Salary, p_Hire_Date, v_Status
    );

    p_Employee_ID := v_ID;
END sp_Insert_Employee;
/

CREATE OR REPLACE FUNCTION fn_Insert_Employee (
    p_First_Name   IN VARCHAR2,
    p_Middle_Name  IN VARCHAR2,
    p_Last_Name    IN VARCHAR2,
    p_Phone        IN VARCHAR2,
    p_City         IN VARCHAR2,
    p_Street       IN VARCHAR2,
    p_Neighborhood IN VARCHAR2,
    p_Salary       IN NUMBER,
    p_Hire_Date    IN DATE,
    p_Status       IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Employee(
        p_First_Name, p_Middle_Name, p_Last_Name, p_Phone, p_City,
        p_Street, p_Neighborhood, p_Salary, p_Hire_Date, p_Status, v_ID
    );
    RETURN v_ID;
END fn_Insert_Employee;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Employee: phone stays unique, excluding the row being updated.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Employee (
    p_Employee_ID  IN NUMBER,
    p_First_Name   IN VARCHAR2,
    p_Middle_Name  IN VARCHAR2,
    p_Last_Name    IN VARCHAR2,
    p_Phone        IN VARCHAR2,
    p_City         IN VARCHAR2,
    p_Street       IN VARCHAR2,
    p_Neighborhood IN VARCHAR2,
    p_Salary       IN NUMBER,
    p_Hire_Date    IN DATE,
    p_Status       IN VARCHAR2
) AS
    v_First_Name   VARCHAR2(50);
    v_Middle_Name  VARCHAR2(50);
    v_Last_Name    VARCHAR2(50);
    v_Phone        VARCHAR2(20);
    v_City         VARCHAR2(50);
    v_Street       VARCHAR2(100);
    v_Neighborhood VARCHAR2(50);
    v_Status       VARCHAR2(20);
    v_Count        NUMBER;
BEGIN
    IF fn_Employee_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Employee ' || p_Employee_ID || ' does not exist');
    END IF;

    v_First_Name   := fn_Require_Text(p_First_Name, 'First_Name', 50);
    v_Middle_Name  := fn_Require_Text(p_Middle_Name, 'Middle_Name', 50);
    v_Last_Name    := fn_Require_Text(p_Last_Name, 'Last_Name', 50);
    v_Phone        := fn_Require_Phone(p_Phone, 'Phone');
    v_City         := fn_Require_Text(p_City, 'City', 50);
    v_Street       := fn_Optional_Text(p_Street, 'Street', 100);
    v_Neighborhood := fn_Optional_Text(p_Neighborhood, 'Neighborhood', 50);

    IF p_Salary IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Salary is required');
    END IF;
    IF p_Salary <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Salary must be greater than 0');
    END IF;

    IF p_Hire_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Hire_Date is required');
    END IF;
    IF p_Hire_Date > SYSDATE THEN
        RAISE_APPLICATION_ERROR(-21008, 'Hire_Date cannot be in the future');
    END IF;

    v_Status := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    SELECT COUNT(*) INTO v_Count
    FROM Employees
    WHERE Phone = v_Phone
      AND Employee_ID <> p_Employee_ID;

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'Phone ''' || v_Phone || ''' is already used by another employee');
    END IF;

    UPDATE Employees
    SET First_Name   = v_First_Name,
        Middle_Name  = v_Middle_Name,
        Last_Name    = v_Last_Name,
        Phone        = v_Phone,
        City         = v_City,
        Street       = v_Street,
        Neighborhood = v_Neighborhood,
        Salary       = p_Salary,
        Hire_Date    = p_Hire_Date,
        Status       = v_Status
    WHERE Employee_ID = p_Employee_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Employee ' || p_Employee_ID || ' does not exist');
    END IF;
END sp_Update_Employee;
/

CREATE OR REPLACE FUNCTION fn_Update_Employee (
    p_Employee_ID  IN NUMBER,
    p_First_Name   IN VARCHAR2,
    p_Middle_Name  IN VARCHAR2,
    p_Last_Name    IN VARCHAR2,
    p_Phone        IN VARCHAR2,
    p_City         IN VARCHAR2,
    p_Street       IN VARCHAR2,
    p_Neighborhood IN VARCHAR2,
    p_Salary       IN NUMBER,
    p_Hire_Date    IN DATE,
    p_Status       IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Employee(
        p_Employee_ID, p_First_Name, p_Middle_Name, p_Last_Name, p_Phone,
        p_City, p_Street, p_Neighborhood, p_Salary, p_Hire_Date, p_Status
    );
    RETURN 1;
END fn_Update_Employee;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Employee:
--   * referenced by history (doctor appointments or payments recorded by
--     the employee) -> soft delete (Employees.Status = 'Inactive');
--   * otherwise -> delete subtype row(s) and then the employee.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Employee (
    p_Employee_ID IN  NUMBER,
    p_Action      OUT VARCHAR2
) AS
    v_Count NUMBER;
BEGIN
    IF fn_Employee_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Employee ' || p_Employee_ID || ' does not exist');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Appointments
    WHERE Doctor_ID = p_Employee_ID;

    IF v_Count = 0 THEN
        SELECT COUNT(*) INTO v_Count
        FROM Payments
        WHERE Created_By_Employee_ID = p_Employee_ID;
    END IF;

    IF v_Count > 0 THEN
        UPDATE Employees SET Status = 'Inactive' WHERE Employee_ID = p_Employee_ID;
        p_Action := 'Deactivated';
    ELSE
        DELETE FROM Doctors WHERE Employee_ID = p_Employee_ID;
        DELETE FROM General_Employees WHERE Employee_ID = p_Employee_ID;
        DELETE FROM Employees WHERE Employee_ID = p_Employee_ID;
        p_Action := 'Deleted';
    END IF;
END sp_Delete_Employee;
/

CREATE OR REPLACE FUNCTION fn_Delete_Employee (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Action VARCHAR2(20);
BEGIN
    sp_Delete_Employee(p_Employee_ID, v_Action);
    RETURN CASE WHEN v_Action = 'Deleted' THEN 1 ELSE 0 END;
END fn_Delete_Employee;
/


-- ============================================================================
-- 4. DOCTORS (subtype of Employees)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Doctor: converts an existing, untyped employee into a Doctor.
-- Rejected if the employee is already a Doctor or a General_Employee
-- (disjoint specialization). License_Number must be unique.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Doctor (
    p_Employee_ID     IN NUMBER,
    p_Specialization  IN VARCHAR2,
    p_License_Number  IN VARCHAR2
) AS
    v_Specialization VARCHAR2(100);
    v_License_Number VARCHAR2(50);
    v_Count          NUMBER;
BEGIN
    IF p_Employee_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Employee_ID is required');
    END IF;
    IF fn_Employee_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Employee ' || p_Employee_ID || ' does not exist');
    END IF;
    IF fn_Doctor_Exists(p_Employee_ID) = 1 THEN
        RAISE_APPLICATION_ERROR(-21009, 'Employee ' || p_Employee_ID || ' is already registered as a Doctor');
    END IF;
    IF fn_General_Employee_Exists(p_Employee_ID) = 1 THEN
        RAISE_APPLICATION_ERROR(-21009,
            'Employee ' || p_Employee_ID || ' is already a General Employee; an employee cannot have both subtypes');
    END IF;

    v_Specialization := fn_Require_Text(p_Specialization, 'Specialization', 100);
    v_License_Number := fn_Require_Text(p_License_Number, 'License_Number', 50);

    SELECT COUNT(*) INTO v_Count
    FROM Doctors
    WHERE UPPER(License_Number) = UPPER(v_License_Number);

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'License_Number ''' || v_License_Number || ''' is already registered');
    END IF;

    INSERT INTO Doctors (Employee_ID, Specialization, License_Number)
    VALUES (p_Employee_ID, v_Specialization, v_License_Number);
END sp_Insert_Doctor;
/

CREATE OR REPLACE FUNCTION fn_Insert_Doctor (
    p_Employee_ID    IN NUMBER,
    p_Specialization IN VARCHAR2,
    p_License_Number IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Insert_Doctor(p_Employee_ID, p_Specialization, p_License_Number);
    RETURN p_Employee_ID;
END fn_Insert_Doctor;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Doctor: specialization / license only (Employee_ID is the key).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Doctor (
    p_Employee_ID     IN NUMBER,
    p_Specialization  IN VARCHAR2,
    p_License_Number  IN VARCHAR2
) AS
    v_Specialization VARCHAR2(100);
    v_License_Number VARCHAR2(50);
    v_Count          NUMBER;
BEGIN
    IF fn_Doctor_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Doctor ' || p_Employee_ID || ' does not exist');
    END IF;

    v_Specialization := fn_Require_Text(p_Specialization, 'Specialization', 100);
    v_License_Number := fn_Require_Text(p_License_Number, 'License_Number', 50);

    SELECT COUNT(*) INTO v_Count
    FROM Doctors
    WHERE UPPER(License_Number) = UPPER(v_License_Number)
      AND Employee_ID <> p_Employee_ID;

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'License_Number ''' || v_License_Number || ''' is already registered');
    END IF;

    UPDATE Doctors
    SET Specialization = v_Specialization,
        License_Number = v_License_Number
    WHERE Employee_ID = p_Employee_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Doctor ' || p_Employee_ID || ' does not exist');
    END IF;
END sp_Update_Doctor;
/

CREATE OR REPLACE FUNCTION fn_Update_Doctor (
    p_Employee_ID    IN NUMBER,
    p_Specialization IN VARCHAR2,
    p_License_Number IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Doctor(p_Employee_ID, p_Specialization, p_License_Number);
    RETURN 1;
END fn_Update_Doctor;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Doctor:
--   * doctor has appointments -> soft delete the employee (Status='Inactive'),
--     keeping the Doctor row for history;
--   * otherwise -> delete the Doctor row; because specialization is total and
--     disjoint, the untyped Employee row is deleted too.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Doctor (
    p_Employee_ID IN  NUMBER,
    p_Action      OUT VARCHAR2
) AS
    v_Count NUMBER;
BEGIN
    IF fn_Doctor_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Doctor ' || p_Employee_ID || ' does not exist');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Appointments
    WHERE Doctor_ID = p_Employee_ID;

    IF v_Count > 0 THEN
        UPDATE Employees SET Status = 'Inactive' WHERE Employee_ID = p_Employee_ID;
        p_Action := 'Deactivated';
    ELSE
        DELETE FROM Doctors WHERE Employee_ID = p_Employee_ID;
        -- Only delete the supertype row if no other (corrupt) subtype remains.
        IF fn_General_Employee_Exists(p_Employee_ID) = 0 THEN
            DELETE FROM Employees WHERE Employee_ID = p_Employee_ID;
        END IF;
        p_Action := 'Deleted';
    END IF;
END sp_Delete_Doctor;
/

CREATE OR REPLACE FUNCTION fn_Delete_Doctor (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Action VARCHAR2(20);
BEGIN
    sp_Delete_Doctor(p_Employee_ID, v_Action);
    RETURN CASE WHEN v_Action = 'Deleted' THEN 1 ELSE 0 END;
END fn_Delete_Doctor;
/


-- ============================================================================
-- 5. GENERAL_EMPLOYEES (subtype of Employees)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_General_Employee: converts an existing, untyped employee into a
-- General Employee and assigns exactly one existing Role.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_General_Employee (
    p_Employee_ID IN NUMBER,
    p_Role_ID     IN NUMBER
) AS
BEGIN
    IF p_Employee_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Employee_ID is required');
    END IF;
    IF fn_Employee_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Employee ' || p_Employee_ID || ' does not exist');
    END IF;
    IF fn_General_Employee_Exists(p_Employee_ID) = 1 THEN
        RAISE_APPLICATION_ERROR(-21009, 'Employee ' || p_Employee_ID || ' is already registered as a General Employee');
    END IF;
    IF fn_Doctor_Exists(p_Employee_ID) = 1 THEN
        RAISE_APPLICATION_ERROR(-21009,
            'Employee ' || p_Employee_ID || ' is already a Doctor; an employee cannot have both subtypes');
    END IF;

    IF p_Role_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Role_ID is required');
    END IF;
    IF fn_Role_Exists(p_Role_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Role ' || p_Role_ID || ' does not exist');
    END IF;

    INSERT INTO General_Employees (Employee_ID, Role_ID)
    VALUES (p_Employee_ID, p_Role_ID);
END sp_Insert_General_Employee;
/

CREATE OR REPLACE FUNCTION fn_Insert_General_Employee (
    p_Employee_ID IN NUMBER,
    p_Role_ID     IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Insert_General_Employee(p_Employee_ID, p_Role_ID);
    RETURN p_Employee_ID;
END fn_Insert_General_Employee;
/

-- ----------------------------------------------------------------------------
-- sp_Update_General_Employee: changes the role (the only mutable attribute).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_General_Employee (
    p_Employee_ID IN NUMBER,
    p_Role_ID     IN NUMBER
) AS
BEGIN
    IF fn_General_Employee_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'General employee ' || p_Employee_ID || ' does not exist');
    END IF;

    IF p_Role_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Role_ID is required');
    END IF;
    IF fn_Role_Exists(p_Role_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Role ' || p_Role_ID || ' does not exist');
    END IF;

    UPDATE General_Employees
    SET Role_ID = p_Role_ID
    WHERE Employee_ID = p_Employee_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'General employee ' || p_Employee_ID || ' does not exist');
    END IF;
END sp_Update_General_Employee;
/

CREATE OR REPLACE FUNCTION fn_Update_General_Employee (
    p_Employee_ID IN NUMBER,
    p_Role_ID     IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Update_General_Employee(p_Employee_ID, p_Role_ID);
    RETURN 1;
END fn_Update_General_Employee;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_General_Employee:
--   * employee has processed payments -> soft delete the employee;
--   * otherwise -> delete the subtype row and the untyped Employee row.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_General_Employee (
    p_Employee_ID IN  NUMBER,
    p_Action      OUT VARCHAR2
) AS
    v_Count NUMBER;
BEGIN
    IF fn_General_Employee_Exists(p_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'General employee ' || p_Employee_ID || ' does not exist');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Payments
    WHERE Created_By_Employee_ID = p_Employee_ID;

    IF v_Count > 0 THEN
        UPDATE Employees SET Status = 'Inactive' WHERE Employee_ID = p_Employee_ID;
        p_Action := 'Deactivated';
    ELSE
        DELETE FROM General_Employees WHERE Employee_ID = p_Employee_ID;
        IF fn_Doctor_Exists(p_Employee_ID) = 0 THEN
            DELETE FROM Employees WHERE Employee_ID = p_Employee_ID;
        END IF;
        p_Action := 'Deleted';
    END IF;
END sp_Delete_General_Employee;
/

CREATE OR REPLACE FUNCTION fn_Delete_General_Employee (p_Employee_ID IN NUMBER) RETURN NUMBER AS
    v_Action VARCHAR2(20);
BEGIN
    sp_Delete_General_Employee(p_Employee_ID, v_Action);
    RETURN CASE WHEN v_Action = 'Deleted' THEN 1 ELSE 0 END;
END fn_Delete_General_Employee;
/


-- ============================================================================
-- 6. MEDICINES (reference catalog)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Medicine: catalog entry must be unique by
-- (Medicine_Name, Dosage_Form, Strength), case-insensitive.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Medicine (
    p_Medicine_Name IN  VARCHAR2,
    p_Dosage_Form   IN  VARCHAR2,
    p_Strength      IN  VARCHAR2,
    p_Status        IN  VARCHAR2,
    p_Medicine_ID   OUT NUMBER
) AS
    v_Medicine_Name VARCHAR2(100);
    v_Dosage_Form   VARCHAR2(50);
    v_Strength      VARCHAR2(50);
    v_Status        VARCHAR2(20);
    v_Count         NUMBER;
    v_ID            NUMBER;
BEGIN
    v_Medicine_Name := fn_Require_Text(p_Medicine_Name, 'Medicine_Name', 100);
    v_Dosage_Form   := fn_Require_Text(p_Dosage_Form, 'Dosage_Form', 50);
    v_Strength      := fn_Require_Text(p_Strength, 'Strength', 50);
    v_Status        := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    SELECT COUNT(*) INTO v_Count
    FROM Medicines
    WHERE UPPER(TRIM(Medicine_Name)) = UPPER(v_Medicine_Name)
      AND UPPER(TRIM(Dosage_Form))   = UPPER(v_Dosage_Form)
      AND UPPER(TRIM(Strength))      = UPPER(v_Strength);

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Medicine ''' || v_Medicine_Name || ' ' || v_Strength || ' (' || v_Dosage_Form || ')'' already exists');
    END IF;

    v_ID := seq_medicine_id.NEXTVAL;

    INSERT INTO Medicines (Medicine_ID, Medicine_Name, Dosage_Form, Strength, Status)
    VALUES (v_ID, v_Medicine_Name, v_Dosage_Form, v_Strength, v_Status);

    p_Medicine_ID := v_ID;
END sp_Insert_Medicine;
/

CREATE OR REPLACE FUNCTION fn_Insert_Medicine (
    p_Medicine_Name IN VARCHAR2,
    p_Dosage_Form   IN VARCHAR2,
    p_Strength      IN VARCHAR2,
    p_Status        IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Medicine(p_Medicine_Name, p_Dosage_Form, p_Strength, p_Status, v_ID);
    RETURN v_ID;
END fn_Insert_Medicine;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Medicine: catalog details may be corrected; deactivating a
-- medicine is allowed and never changes historical prescriptions.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Medicine (
    p_Medicine_ID   IN NUMBER,
    p_Medicine_Name IN VARCHAR2,
    p_Dosage_Form   IN VARCHAR2,
    p_Strength      IN VARCHAR2,
    p_Status        IN VARCHAR2
) AS
    v_Medicine_Name VARCHAR2(100);
    v_Dosage_Form   VARCHAR2(50);
    v_Strength      VARCHAR2(50);
    v_Status        VARCHAR2(20);
    v_Count         NUMBER;
BEGIN
    IF fn_Medicine_Exists(p_Medicine_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Medicine ' || p_Medicine_ID || ' does not exist');
    END IF;

    v_Medicine_Name := fn_Require_Text(p_Medicine_Name, 'Medicine_Name', 100);
    v_Dosage_Form   := fn_Require_Text(p_Dosage_Form, 'Dosage_Form', 50);
    v_Strength      := fn_Require_Text(p_Strength, 'Strength', 50);
    v_Status        := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    SELECT COUNT(*) INTO v_Count
    FROM Medicines
    WHERE UPPER(TRIM(Medicine_Name)) = UPPER(v_Medicine_Name)
      AND UPPER(TRIM(Dosage_Form))   = UPPER(v_Dosage_Form)
      AND UPPER(TRIM(Strength))      = UPPER(v_Strength)
      AND Medicine_ID <> p_Medicine_ID;

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Medicine ''' || v_Medicine_Name || ' ' || v_Strength || ' (' || v_Dosage_Form || ')'' already exists');
    END IF;

    UPDATE Medicines
    SET Medicine_Name = v_Medicine_Name,
        Dosage_Form   = v_Dosage_Form,
        Strength      = v_Strength,
        Status        = v_Status
    WHERE Medicine_ID = p_Medicine_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Medicine ' || p_Medicine_ID || ' does not exist');
    END IF;
END sp_Update_Medicine;
/

CREATE OR REPLACE FUNCTION fn_Update_Medicine (
    p_Medicine_ID   IN NUMBER,
    p_Medicine_Name IN VARCHAR2,
    p_Dosage_Form   IN VARCHAR2,
    p_Strength      IN VARCHAR2,
    p_Status        IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Medicine(p_Medicine_ID, p_Medicine_Name, p_Dosage_Form, p_Strength, p_Status);
    RETURN 1;
END fn_Update_Medicine;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Medicine: de-activated when prescribed in history, otherwise
-- physically removed.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Medicine (
    p_Medicine_ID IN  NUMBER,
    p_Action      OUT VARCHAR2
) AS
    v_Count NUMBER;
BEGIN
    IF fn_Medicine_Exists(p_Medicine_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Medicine ' || p_Medicine_ID || ' does not exist');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Prescription_Medicines
    WHERE Medicine_ID = p_Medicine_ID;

    IF v_Count > 0 THEN
        UPDATE Medicines SET Status = 'Inactive' WHERE Medicine_ID = p_Medicine_ID;
        p_Action := 'Deactivated';
    ELSE
        DELETE FROM Medicines WHERE Medicine_ID = p_Medicine_ID;
        p_Action := 'Deleted';
    END IF;
END sp_Delete_Medicine;
/

CREATE OR REPLACE FUNCTION fn_Delete_Medicine (p_Medicine_ID IN NUMBER) RETURN NUMBER AS
    v_Action VARCHAR2(20);
BEGIN
    sp_Delete_Medicine(p_Medicine_ID, v_Action);
    RETURN CASE WHEN v_Action = 'Deleted' THEN 1 ELSE 0 END;
END fn_Delete_Medicine;
/


-- ============================================================================
-- 7. SERVICES (reference catalog)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Service: Service_Name unique (case-insensitive); Price >= 0
-- (free services are allowed).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Service (
    p_Service_Name IN  VARCHAR2,
    p_Description  IN  VARCHAR2,
    p_Price        IN  NUMBER,
    p_Status       IN  VARCHAR2,
    p_Service_ID   OUT NUMBER
) AS
    v_Service_Name VARCHAR2(100);
    v_Description  VARCHAR2(200);
    v_Status       VARCHAR2(20);
    v_Count        NUMBER;
    v_ID           NUMBER;
BEGIN
    v_Service_Name := fn_Require_Text(p_Service_Name, 'Service_Name', 100);
    v_Description  := fn_Optional_Text(p_Description, 'Description', 200);

    IF p_Price IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Price is required');
    END IF;
    IF p_Price < 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Price cannot be negative');
    END IF;
    IF p_Price > 99999999.99 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Price exceeds the maximum allowed by Services.Price (99999999.99)');
    END IF;

    v_Status := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    SELECT COUNT(*) INTO v_Count
    FROM Services
    WHERE UPPER(Service_Name) = UPPER(v_Service_Name);

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'Service ''' || v_Service_Name || ''' already exists');
    END IF;

    v_ID := seq_service_id.NEXTVAL;

    INSERT INTO Services (Service_ID, Service_Name, Description, Price, Status)
    VALUES (v_ID, v_Service_Name, v_Description, p_Price, v_Status);

    p_Service_ID := v_ID;
END sp_Insert_Service;
/

CREATE OR REPLACE FUNCTION fn_Insert_Service (
    p_Service_Name IN VARCHAR2,
    p_Description  IN VARCHAR2,
    p_Price        IN NUMBER,
    p_Status       IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Service(p_Service_Name, p_Description, p_Price, p_Status, v_ID);
    RETURN v_ID;
END fn_Insert_Service;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Service: changing Price does NOT touch Invoice_Services.Unit_Price
-- (historical charged prices are preserved by design).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Service (
    p_Service_ID   IN NUMBER,
    p_Service_Name IN VARCHAR2,
    p_Description  IN VARCHAR2,
    p_Price        IN NUMBER,
    p_Status       IN VARCHAR2
) AS
    v_Service_Name VARCHAR2(100);
    v_Description  VARCHAR2(200);
    v_Status       VARCHAR2(20);
    v_Count        NUMBER;
BEGIN
    IF fn_Service_Exists(p_Service_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Service ' || p_Service_ID || ' does not exist');
    END IF;

    v_Service_Name := fn_Require_Text(p_Service_Name, 'Service_Name', 100);
    v_Description  := fn_Optional_Text(p_Description, 'Description', 200);

    IF p_Price IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Price is required');
    END IF;
    IF p_Price < 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Price cannot be negative');
    END IF;
    IF p_Price > 99999999.99 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Price exceeds the maximum allowed by Services.Price (99999999.99)');
    END IF;

    v_Status := fn_Require_Domain(p_Status, 'Status', 'Active,Inactive');

    SELECT COUNT(*) INTO v_Count
    FROM Services
    WHERE UPPER(Service_Name) = UPPER(v_Service_Name)
      AND Service_ID <> p_Service_ID;

    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004, 'Service ''' || v_Service_Name || ''' already exists');
    END IF;

    UPDATE Services
    SET Service_Name = v_Service_Name,
        Description  = v_Description,
        Price        = p_Price,
        Status       = v_Status
    WHERE Service_ID = p_Service_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Service ' || p_Service_ID || ' does not exist');
    END IF;
END sp_Update_Service;
/

CREATE OR REPLACE FUNCTION fn_Update_Service (
    p_Service_ID   IN NUMBER,
    p_Service_Name IN VARCHAR2,
    p_Description  IN VARCHAR2,
    p_Price        IN NUMBER,
    p_Status       IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Service(p_Service_ID, p_Service_Name, p_Description, p_Price, p_Status);
    RETURN 1;
END fn_Update_Service;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Service: de-activated when invoiced in history, otherwise
-- physically removed.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Service (
    p_Service_ID IN  NUMBER,
    p_Action     OUT VARCHAR2
) AS
    v_Count NUMBER;
BEGIN
    IF fn_Service_Exists(p_Service_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Service ' || p_Service_ID || ' does not exist');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Invoice_Services
    WHERE Service_ID = p_Service_ID;

    IF v_Count > 0 THEN
        UPDATE Services SET Status = 'Inactive' WHERE Service_ID = p_Service_ID;
        p_Action := 'Deactivated';
    ELSE
        DELETE FROM Services WHERE Service_ID = p_Service_ID;
        p_Action := 'Deleted';
    END IF;
END sp_Delete_Service;
/

CREATE OR REPLACE FUNCTION fn_Delete_Service (p_Service_ID IN NUMBER) RETURN NUMBER AS
    v_Action VARCHAR2(20);
BEGIN
    sp_Delete_Service(p_Service_ID, v_Action);
    RETURN CASE WHEN v_Action = 'Deleted' THEN 1 ELSE 0 END;
END fn_Delete_Service;
/


-- ============================================================================
-- 8. APPOINTMENTS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Appointment: patient and an ACTIVE doctor must exist;
-- Appointment_Type and Status must be in their controlled domains.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Appointment (
    p_Patient_ID        IN  NUMBER,
    p_Doctor_ID         IN  NUMBER,
    p_Appointment_Date  IN  DATE,
    p_Appointment_Type  IN  VARCHAR2,
    p_Status            IN  VARCHAR2,
    p_Reason_for_Visit  IN  VARCHAR2,
    p_Appointment_ID    OUT NUMBER
) AS
    v_Appointment_Type VARCHAR2(20);
    v_Status           VARCHAR2(20);
    v_Reason           VARCHAR2(500);
    v_ID               NUMBER;
BEGIN
    IF p_Patient_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Patient_ID is required');
    END IF;
    IF fn_Patient_Exists(p_Patient_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Patient ' || p_Patient_ID || ' does not exist');
    END IF;

    IF p_Doctor_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Doctor_ID is required');
    END IF;
    IF fn_Doctor_Exists(p_Doctor_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Doctor ' || p_Doctor_ID || ' does not exist');
    END IF;
    IF fn_Doctor_Is_Active(p_Doctor_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21020,
            'Cannot assign an appointment to doctor ' || p_Doctor_ID || ': the doctor is not active');
    END IF;

    IF p_Appointment_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_Date is required');
    END IF;

    v_Appointment_Type := fn_Require_Domain(p_Appointment_Type, 'Appointment_Type', 'Scheduled,Walk-in');
    v_Status           := fn_Require_Domain(p_Status, 'Status', 'Scheduled,Completed,Cancelled,No-show');
    v_Reason           := fn_Require_Text(p_Reason_for_Visit, 'Reason_for_Visit', 500);

    v_ID := seq_appointment_id.NEXTVAL;

    INSERT INTO Appointments (
        Appointment_ID, Patient_ID, Doctor_ID, Appointment_Date,
        Appointment_Type, Status, Reason_for_Visit
    ) VALUES (
        v_ID, p_Patient_ID, p_Doctor_ID, p_Appointment_Date,
        v_Appointment_Type, v_Status, v_Reason
    );

    p_Appointment_ID := v_ID;
END sp_Insert_Appointment;
/

CREATE OR REPLACE FUNCTION fn_Insert_Appointment (
    p_Patient_ID       IN NUMBER,
    p_Doctor_ID        IN NUMBER,
    p_Appointment_Date IN DATE,
    p_Appointment_Type IN VARCHAR2,
    p_Status           IN VARCHAR2,
    p_Reason_for_Visit IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Appointment(
        p_Patient_ID, p_Doctor_ID, p_Appointment_Date, p_Appointment_Type,
        p_Status, p_Reason_for_Visit, v_ID
    );
    RETURN v_ID;
END fn_Insert_Appointment;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Appointment: re-validates the whole appointment and protects
-- consistency with existing child rows:
--   * Appointment_Date cannot move after an existing Record_Date,
--     Prescription_Date or Issue_Date;
--   * status Cancelled is rejected when a medical record, prescription or
--     invoice exists; No-show is rejected when a medical record or
--     prescription exists; reverting to Scheduled is rejected when any child
--     exists.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Appointment (
    p_Appointment_ID   IN NUMBER,
    p_Patient_ID       IN NUMBER,
    p_Doctor_ID        IN NUMBER,
    p_Appointment_Date IN DATE,
    p_Appointment_Type IN VARCHAR2,
    p_Status           IN VARCHAR2,
    p_Reason_for_Visit IN VARCHAR2
) AS
    v_Appointment_Type VARCHAR2(20);
    v_Status           VARCHAR2(20);
    v_Reason           VARCHAR2(500);
    v_Count            NUMBER;
BEGIN
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    IF p_Patient_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Patient_ID is required');
    END IF;
    IF fn_Patient_Exists(p_Patient_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Patient ' || p_Patient_ID || ' does not exist');
    END IF;

    IF p_Doctor_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Doctor_ID is required');
    END IF;
    IF fn_Doctor_Exists(p_Doctor_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Doctor ' || p_Doctor_ID || ' does not exist');
    END IF;
    IF fn_Doctor_Is_Active(p_Doctor_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21020,
            'Cannot assign an appointment to doctor ' || p_Doctor_ID || ': the doctor is not active');
    END IF;

    IF p_Appointment_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_Date is required');
    END IF;

    v_Appointment_Type := fn_Require_Domain(p_Appointment_Type, 'Appointment_Type', 'Scheduled,Walk-in');
    v_Status           := fn_Require_Domain(p_Status, 'Status', 'Scheduled,Completed,Cancelled,No-show');
    v_Reason           := fn_Require_Text(p_Reason_for_Visit, 'Reason_for_Visit', 500);

    -- The new appointment date must not be later than dates already recorded
    -- on its child rows.
    SELECT COUNT(*) INTO v_Count
    FROM Medical_Records
    WHERE Appointment_ID = p_Appointment_ID
      AND Record_Date < p_Appointment_Date;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Appointment_Date cannot be later than the existing medical record date of appointment ' || p_Appointment_ID);
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Prescriptions
    WHERE Appointment_ID = p_Appointment_ID
      AND Prescription_Date < p_Appointment_Date;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Appointment_Date cannot be later than the existing prescription date of appointment ' || p_Appointment_ID);
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Invoices
    WHERE Appointment_ID = p_Appointment_ID
      AND Issue_Date < p_Appointment_Date;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Appointment_Date cannot be later than the existing invoice issue date of appointment ' || p_Appointment_ID);
    END IF;

    -- Status rules against existing children.
    IF v_Status IN ('Cancelled', 'No-show') THEN
        SELECT COUNT(*) INTO v_Count
        FROM Medical_Records
        WHERE Appointment_ID = p_Appointment_ID;
        IF v_Count > 0 THEN
            RAISE_APPLICATION_ERROR(-21024,
                'Appointment ' || p_Appointment_ID || ' cannot be ' || v_Status || ' because it has a medical record');
        END IF;

        SELECT COUNT(*) INTO v_Count
        FROM Prescriptions
        WHERE Appointment_ID = p_Appointment_ID;
        IF v_Count > 0 THEN
            RAISE_APPLICATION_ERROR(-21024,
                'Appointment ' || p_Appointment_ID || ' cannot be ' || v_Status || ' because it has prescription(s)');
        END IF;
    END IF;

    IF v_Status = 'Cancelled' THEN
        SELECT COUNT(*) INTO v_Count
        FROM Invoices
        WHERE Appointment_ID = p_Appointment_ID;
        IF v_Count > 0 THEN
            RAISE_APPLICATION_ERROR(-21024,
                'Appointment ' || p_Appointment_ID || ' cannot be Cancelled because it has an invoice');
        END IF;
    END IF;

    IF v_Status = 'Scheduled' THEN
        SELECT COUNT(*) INTO v_Count
        FROM Medical_Records
        WHERE Appointment_ID = p_Appointment_ID;
        IF v_Count > 0 THEN
            RAISE_APPLICATION_ERROR(-21024,
                'Appointment ' || p_Appointment_ID || ' cannot be set back to Scheduled because a medical record exists');
        END IF;

        SELECT COUNT(*) INTO v_Count
        FROM Prescriptions
        WHERE Appointment_ID = p_Appointment_ID;
        IF v_Count > 0 THEN
            RAISE_APPLICATION_ERROR(-21024,
                'Appointment ' || p_Appointment_ID || ' cannot be set back to Scheduled because prescription(s) exist');
        END IF;

        SELECT COUNT(*) INTO v_Count
        FROM Invoices
        WHERE Appointment_ID = p_Appointment_ID;
        IF v_Count > 0 THEN
            RAISE_APPLICATION_ERROR(-21024,
                'Appointment ' || p_Appointment_ID || ' cannot be set back to Scheduled because an invoice exists');
        END IF;
    END IF;

    UPDATE Appointments
    SET Patient_ID        = p_Patient_ID,
        Doctor_ID         = p_Doctor_ID,
        Appointment_Date  = p_Appointment_Date,
        Appointment_Type  = v_Appointment_Type,
        Status            = v_Status,
        Reason_for_Visit  = v_Reason
    WHERE Appointment_ID = p_Appointment_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;
END sp_Update_Appointment;
/

CREATE OR REPLACE FUNCTION fn_Update_Appointment (
    p_Appointment_ID   IN NUMBER,
    p_Patient_ID       IN NUMBER,
    p_Doctor_ID        IN NUMBER,
    p_Appointment_Date IN DATE,
    p_Appointment_Type IN VARCHAR2,
    p_Status           IN VARCHAR2,
    p_Reason_for_Visit IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Appointment(
        p_Appointment_ID, p_Patient_ID, p_Doctor_ID, p_Appointment_Date,
        p_Appointment_Type, p_Status, p_Reason_for_Visit
    );
    RETURN 1;
END fn_Update_Appointment;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Appointment: cascades in dependency order to Prescription_Medicines,
-- Prescriptions, Payments, Invoice_Services, Invoices, Medical_Records and
-- finally the appointment. Everything happens in the caller's transaction.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Appointment (
    p_Appointment_ID IN NUMBER
) AS
BEGIN
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    DELETE FROM Payments
    WHERE Invoice_No IN (SELECT Invoice_No FROM Invoices WHERE Appointment_ID = p_Appointment_ID);

    DELETE FROM Invoice_Services
    WHERE Invoice_No IN (SELECT Invoice_No FROM Invoices WHERE Appointment_ID = p_Appointment_ID);

    DELETE FROM Invoices
    WHERE Appointment_ID = p_Appointment_ID;

    DELETE FROM Prescription_Medicines
    WHERE Prescription_No IN (SELECT Prescription_No FROM Prescriptions WHERE Appointment_ID = p_Appointment_ID);

    DELETE FROM Prescriptions
    WHERE Appointment_ID = p_Appointment_ID;

    DELETE FROM Medical_Records
    WHERE Appointment_ID = p_Appointment_ID;

    DELETE FROM Appointments
    WHERE Appointment_ID = p_Appointment_ID;
END sp_Delete_Appointment;
/

CREATE OR REPLACE FUNCTION fn_Delete_Appointment (p_Appointment_ID IN NUMBER) RETURN NUMBER AS
BEGIN
    sp_Delete_Appointment(p_Appointment_ID);
    RETURN 1;
END fn_Delete_Appointment;
/


-- ============================================================================
-- 9. MEDICAL_RECORDS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Medical_Record: one record per appointment; appointment must not
-- be Cancelled/No-show; Record_Date >= Appointment_Date.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Medical_Record (
    p_Appointment_ID  IN  NUMBER,
    p_Diagnosis       IN  VARCHAR2,
    p_Clinical_Notes  IN  VARCHAR2,
    p_Record_Date     IN  DATE,
    p_Record_No       OUT NUMBER
) AS
    v_Diagnosis      VARCHAR2(500);
    v_Clinical_Notes VARCHAR2(1000);
    v_Appt_Status    VARCHAR2(20);
    v_Appt_Date      DATE;
    v_Count          NUMBER;
    v_ID             NUMBER;
BEGIN
    IF p_Appointment_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_ID is required');
    END IF;
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    v_Diagnosis      := fn_Require_Text(p_Diagnosis, 'Diagnosis', 500);
    v_Clinical_Notes := fn_Optional_Text(p_Clinical_Notes, 'Clinical_Notes', 1000);

    IF p_Record_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Record_Date is required');
    END IF;

    SELECT Status, Appointment_Date INTO v_Appt_Status, v_Appt_Date
    FROM Appointments
    WHERE Appointment_ID = p_Appointment_ID;

    IF v_Appt_Status IN ('Cancelled', 'No-show') THEN
        RAISE_APPLICATION_ERROR(-21024,
            'Cannot create a medical record for a ' || v_Appt_Status || ' appointment');
    END IF;

    IF p_Record_Date < v_Appt_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Record_Date (' || TO_CHAR(p_Record_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the appointment date (' || TO_CHAR(v_Appt_Date, 'YYYY-MM-DD') || ')');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Medical_Records
    WHERE Appointment_ID = p_Appointment_ID;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Appointment ' || p_Appointment_ID || ' already has a medical record (one record per appointment)');
    END IF;

    v_ID := seq_record_no.NEXTVAL;

    INSERT INTO Medical_Records (Record_No, Appointment_ID, Diagnosis, Clinical_Notes, Record_Date)
    VALUES (v_ID, p_Appointment_ID, v_Diagnosis, v_Clinical_Notes, p_Record_Date);

    p_Record_No := v_ID;
END sp_Insert_Medical_Record;
/

CREATE OR REPLACE FUNCTION fn_Insert_Medical_Record (
    p_Appointment_ID IN NUMBER,
    p_Diagnosis      IN VARCHAR2,
    p_Clinical_Notes IN VARCHAR2,
    p_Record_Date    IN DATE
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Medical_Record(p_Appointment_ID, p_Diagnosis, p_Clinical_Notes, p_Record_Date, v_ID);
    RETURN v_ID;
END fn_Insert_Medical_Record;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Medical_Record: Appointment_ID may be corrected, but the target
-- appointment must not already have another record; status and date rules
-- are re-validated.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Medical_Record (
    p_Record_No       IN NUMBER,
    p_Appointment_ID  IN NUMBER,
    p_Diagnosis       IN VARCHAR2,
    p_Clinical_Notes  IN VARCHAR2,
    p_Record_Date     IN DATE
) AS
    v_Diagnosis      VARCHAR2(500);
    v_Clinical_Notes VARCHAR2(1000);
    v_Appt_Status    VARCHAR2(20);
    v_Appt_Date      DATE;
    v_Count          NUMBER;
BEGIN
    IF fn_Medical_Record_Exists(p_Record_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Medical record ' || p_Record_No || ' does not exist');
    END IF;

    IF p_Appointment_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_ID is required');
    END IF;
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    v_Diagnosis      := fn_Require_Text(p_Diagnosis, 'Diagnosis', 500);
    v_Clinical_Notes := fn_Optional_Text(p_Clinical_Notes, 'Clinical_Notes', 1000);

    IF p_Record_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Record_Date is required');
    END IF;

    SELECT Status, Appointment_Date INTO v_Appt_Status, v_Appt_Date
    FROM Appointments
    WHERE Appointment_ID = p_Appointment_ID;

    IF v_Appt_Status IN ('Cancelled', 'No-show') THEN
        RAISE_APPLICATION_ERROR(-21024,
            'Cannot keep a medical record for a ' || v_Appt_Status || ' appointment');
    END IF;

    IF p_Record_Date < v_Appt_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Record_Date (' || TO_CHAR(p_Record_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the appointment date (' || TO_CHAR(v_Appt_Date, 'YYYY-MM-DD') || ')');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Medical_Records
    WHERE Appointment_ID = p_Appointment_ID
      AND Record_No <> p_Record_No;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Appointment ' || p_Appointment_ID || ' already has another medical record (one record per appointment)');
    END IF;

    UPDATE Medical_Records
    SET Appointment_ID = p_Appointment_ID,
        Diagnosis      = v_Diagnosis,
        Clinical_Notes = v_Clinical_Notes,
        Record_Date    = p_Record_Date
    WHERE Record_No = p_Record_No;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Medical record ' || p_Record_No || ' does not exist');
    END IF;
END sp_Update_Medical_Record;
/

CREATE OR REPLACE FUNCTION fn_Update_Medical_Record (
    p_Record_No      IN NUMBER,
    p_Appointment_ID IN NUMBER,
    p_Diagnosis      IN VARCHAR2,
    p_Clinical_Notes IN VARCHAR2,
    p_Record_Date    IN DATE
) RETURN NUMBER AS
BEGIN
    sp_Update_Medical_Record(p_Record_No, p_Appointment_ID, p_Diagnosis, p_Clinical_Notes, p_Record_Date);
    RETURN 1;
END fn_Update_Medical_Record;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Medical_Record: removes the record (no dependent rows exist).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Medical_Record (
    p_Record_No IN NUMBER
) AS
BEGIN
    IF fn_Medical_Record_Exists(p_Record_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Medical record ' || p_Record_No || ' does not exist');
    END IF;

    DELETE FROM Medical_Records WHERE Record_No = p_Record_No;
END sp_Delete_Medical_Record;
/

CREATE OR REPLACE FUNCTION fn_Delete_Medical_Record (p_Record_No IN NUMBER) RETURN NUMBER AS
BEGIN
    sp_Delete_Medical_Record(p_Record_No);
    RETURN 1;
END fn_Delete_Medical_Record;
/


-- ============================================================================
-- 10. PRESCRIPTIONS
-- ============================================================================
-- NOTE: after sp_Insert_Prescription / fn_Insert_Prescription the caller must
-- add at least one medicine line with sp_Insert_Prescription_Medicine in the
-- SAME transaction before COMMIT. The "at least one medicine" rule is then
-- enforced by trg_prescription_medicine_count on every UPDATE of the
-- prescription and by sp_Delete_Prescription_Medicine when a line is removed.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Prescription: appointment must exist, must not be Cancelled or
-- No-show, and Prescription_Date >= Appointment_Date.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Prescription (
    p_Appointment_ID       IN  NUMBER,
    p_Prescription_Date    IN  DATE,
    p_General_Instructions IN  VARCHAR2,
    p_Prescription_No      OUT NUMBER
) AS
    v_Instructions VARCHAR2(1000);
    v_Appt_Status  VARCHAR2(20);
    v_Appt_Date    DATE;
    v_ID           NUMBER;
BEGIN
    IF p_Appointment_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_ID is required');
    END IF;
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    IF p_Prescription_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Prescription_Date is required');
    END IF;

    v_Instructions := fn_Optional_Text(p_General_Instructions, 'General_Instructions', 1000);

    SELECT Status, Appointment_Date INTO v_Appt_Status, v_Appt_Date
    FROM Appointments
    WHERE Appointment_ID = p_Appointment_ID;

    IF v_Appt_Status IN ('Cancelled', 'No-show') THEN
        RAISE_APPLICATION_ERROR(-21024,
            'Cannot create a prescription for a ' || v_Appt_Status || ' appointment');
    END IF;

    IF p_Prescription_Date < v_Appt_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Prescription_Date (' || TO_CHAR(p_Prescription_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the appointment date (' || TO_CHAR(v_Appt_Date, 'YYYY-MM-DD') || ')');
    END IF;

    v_ID := seq_prescription_no.NEXTVAL;

    INSERT INTO Prescriptions (Prescription_No, Appointment_ID, Prescription_Date, General_Instructions)
    VALUES (v_ID, p_Appointment_ID, p_Prescription_Date, v_Instructions);

    p_Prescription_No := v_ID;
END sp_Insert_Prescription;
/

CREATE OR REPLACE FUNCTION fn_Insert_Prescription (
    p_Appointment_ID       IN NUMBER,
    p_Prescription_Date    IN DATE,
    p_General_Instructions IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Prescription(p_Appointment_ID, p_Prescription_Date, p_General_Instructions, v_ID);
    RETURN v_ID;
END fn_Insert_Prescription;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Prescription: re-validates the appointment/date and requires at
-- least one medicine line (same rule as trg_prescription_medicine_count).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Prescription (
    p_Prescription_No      IN NUMBER,
    p_Appointment_ID       IN NUMBER,
    p_Prescription_Date    IN DATE,
    p_General_Instructions IN VARCHAR2
) AS
    v_Instructions VARCHAR2(1000);
    v_Appt_Status  VARCHAR2(20);
    v_Appt_Date    DATE;
BEGIN
    IF fn_Prescription_Exists(p_Prescription_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Prescription ' || p_Prescription_No || ' does not exist');
    END IF;

    IF p_Appointment_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_ID is required');
    END IF;
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    IF p_Prescription_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Prescription_Date is required');
    END IF;

    v_Instructions := fn_Optional_Text(p_General_Instructions, 'General_Instructions', 1000);

    SELECT Status, Appointment_Date INTO v_Appt_Status, v_Appt_Date
    FROM Appointments
    WHERE Appointment_ID = p_Appointment_ID;

    IF v_Appt_Status IN ('Cancelled', 'No-show') THEN
        RAISE_APPLICATION_ERROR(-21024,
            'Cannot keep a prescription for a ' || v_Appt_Status || ' appointment');
    END IF;

    IF p_Prescription_Date < v_Appt_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Prescription_Date (' || TO_CHAR(p_Prescription_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the appointment date (' || TO_CHAR(v_Appt_Date, 'YYYY-MM-DD') || ')');
    END IF;

    IF fn_Prescription_Medicine_Count(p_Prescription_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21031,
            'Prescription ' || p_Prescription_No || ' must contain at least one medicine before it is updated');
    END IF;

    UPDATE Prescriptions
    SET Appointment_ID       = p_Appointment_ID,
        Prescription_Date    = p_Prescription_Date,
        General_Instructions = v_Instructions
    WHERE Prescription_No = p_Prescription_No;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Prescription ' || p_Prescription_No || ' does not exist');
    END IF;
END sp_Update_Prescription;
/

CREATE OR REPLACE FUNCTION fn_Update_Prescription (
    p_Prescription_No      IN NUMBER,
    p_Appointment_ID       IN NUMBER,
    p_Prescription_Date    IN DATE,
    p_General_Instructions IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Prescription(p_Prescription_No, p_Appointment_ID, p_Prescription_Date, p_General_Instructions);
    RETURN 1;
END fn_Update_Prescription;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Prescription: deletes the medicine lines first, then the
-- prescription (so the "at least one medicine" rule does not block removal
-- of the whole prescription).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Prescription (
    p_Prescription_No IN NUMBER
) AS
BEGIN
    IF fn_Prescription_Exists(p_Prescription_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Prescription ' || p_Prescription_No || ' does not exist');
    END IF;

    DELETE FROM Prescription_Medicines WHERE Prescription_No = p_Prescription_No;
    DELETE FROM Prescriptions WHERE Prescription_No = p_Prescription_No;
END sp_Delete_Prescription;
/

CREATE OR REPLACE FUNCTION fn_Delete_Prescription (p_Prescription_No IN NUMBER) RETURN NUMBER AS
BEGIN
    sp_Delete_Prescription(p_Prescription_No);
    RETURN 1;
END fn_Delete_Prescription;
/


-- ============================================================================
-- 11. PRESCRIPTION_MEDICINES (associative, composite PK)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Prescription_Medicine: the prescription must exist, the medicine
-- must exist AND be Active, Dosage/Frequency must be supplied, Duration_Days
-- must be a positive whole number, and the medicine may not be repeated in
-- the same prescription.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Prescription_Medicine (
    p_Prescription_No IN NUMBER,
    p_Medicine_ID     IN NUMBER,
    p_Dosage          IN VARCHAR2,
    p_Frequency       IN VARCHAR2,
    p_Duration_Days   IN NUMBER
) AS
    v_Dosage   VARCHAR2(50);
    v_Frequency VARCHAR2(50);
BEGIN
    IF p_Prescription_No IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Prescription_No is required');
    END IF;
    IF fn_Prescription_Exists(p_Prescription_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Prescription ' || p_Prescription_No || ' does not exist');
    END IF;

    IF p_Medicine_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Medicine_ID is required');
    END IF;
    IF fn_Medicine_Exists(p_Medicine_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Medicine ' || p_Medicine_ID || ' does not exist');
    END IF;
    IF fn_Medicine_Is_Active(p_Medicine_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21021,
            'Cannot add inactive medicine ' || p_Medicine_ID || ' to a prescription');
    END IF;

    v_Dosage    := fn_Require_Text(p_Dosage, 'Dosage', 50);
    v_Frequency := fn_Require_Text(p_Frequency, 'Frequency', 50);

    IF p_Duration_Days IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Duration_Days is required');
    END IF;
    IF p_Duration_Days <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Duration_Days must be greater than 0');
    END IF;
    IF p_Duration_Days <> TRUNC(p_Duration_Days) THEN
        RAISE_APPLICATION_ERROR(-21006, 'Duration_Days must be a whole number of days');
    END IF;
    IF p_Duration_Days > 99999 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Duration_Days exceeds the maximum allowed by Duration_Days NUMBER(5) (99999)');
    END IF;

    IF fn_Prescription_Medicine_Exists(p_Prescription_No, p_Medicine_ID) = 1 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Medicine ' || p_Medicine_ID || ' is already included in prescription ' || p_Prescription_No);
    END IF;

    INSERT INTO Prescription_Medicines (Prescription_No, Medicine_ID, Dosage, Frequency, Duration_Days)
    VALUES (p_Prescription_No, p_Medicine_ID, v_Dosage, v_Frequency, p_Duration_Days);
END sp_Insert_Prescription_Medicine;
/

CREATE OR REPLACE FUNCTION fn_Insert_Prescription_Medicine (
    p_Prescription_No IN NUMBER,
    p_Medicine_ID     IN NUMBER,
    p_Dosage          IN VARCHAR2,
    p_Frequency       IN VARCHAR2,
    p_Duration_Days   IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Insert_Prescription_Medicine(p_Prescription_No, p_Medicine_ID, p_Dosage, p_Frequency, p_Duration_Days);
    RETURN 1;
END fn_Insert_Prescription_Medicine;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Prescription_Medicine: updates dosage/frequency/duration for the
-- identified line (composite key is not changed). The medicine must still be
-- Active, as required by trg_prescription_medicine_status.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Prescription_Medicine (
    p_Prescription_No IN NUMBER,
    p_Medicine_ID     IN NUMBER,
    p_Dosage          IN VARCHAR2,
    p_Frequency       IN VARCHAR2,
    p_Duration_Days   IN NUMBER
) AS
    v_Dosage    VARCHAR2(50);
    v_Frequency VARCHAR2(50);
BEGIN
    IF fn_Prescription_Medicine_Exists(p_Prescription_No, p_Medicine_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003,
            'Prescription ' || p_Prescription_No || ' does not contain medicine ' || p_Medicine_ID);
    END IF;

    IF fn_Medicine_Is_Active(p_Medicine_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21021,
            'Cannot keep inactive medicine ' || p_Medicine_ID || ' on a prescription');
    END IF;

    v_Dosage    := fn_Require_Text(p_Dosage, 'Dosage', 50);
    v_Frequency := fn_Require_Text(p_Frequency, 'Frequency', 50);

    IF p_Duration_Days IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Duration_Days is required');
    END IF;
    IF p_Duration_Days <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Duration_Days must be greater than 0');
    END IF;
    IF p_Duration_Days <> TRUNC(p_Duration_Days) THEN
        RAISE_APPLICATION_ERROR(-21006, 'Duration_Days must be a whole number of days');
    END IF;
    IF p_Duration_Days > 99999 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Duration_Days exceeds the maximum allowed by Duration_Days NUMBER(5) (99999)');
    END IF;

    UPDATE Prescription_Medicines
    SET Dosage        = v_Dosage,
        Frequency     = v_Frequency,
        Duration_Days = p_Duration_Days
    WHERE Prescription_No = p_Prescription_No
      AND Medicine_ID = p_Medicine_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003,
            'Prescription ' || p_Prescription_No || ' does not contain medicine ' || p_Medicine_ID);
    END IF;
END sp_Update_Prescription_Medicine;
/

CREATE OR REPLACE FUNCTION fn_Update_Prescription_Medicine (
    p_Prescription_No IN NUMBER,
    p_Medicine_ID     IN NUMBER,
    p_Dosage          IN VARCHAR2,
    p_Frequency       IN VARCHAR2,
    p_Duration_Days   IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Update_Prescription_Medicine(p_Prescription_No, p_Medicine_ID, p_Dosage, p_Frequency, p_Duration_Days);
    RETURN 1;
END fn_Update_Prescription_Medicine;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Prescription_Medicine: removing the LAST medicine of a
-- prescription is rejected; delete the prescription itself instead.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Prescription_Medicine (
    p_Prescription_No IN NUMBER,
    p_Medicine_ID     IN NUMBER
) AS
    v_Count NUMBER;
BEGIN
    IF fn_Prescription_Medicine_Exists(p_Prescription_No, p_Medicine_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003,
            'Prescription ' || p_Prescription_No || ' does not contain medicine ' || p_Medicine_ID);
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Prescription_Medicines
    WHERE Prescription_No = p_Prescription_No;

    IF v_Count <= 1 THEN
        RAISE_APPLICATION_ERROR(-21031,
            'Cannot remove the last medicine of prescription ' || p_Prescription_No ||
            ': a prescription must contain at least one medicine. Delete the prescription instead.');
    END IF;

    DELETE FROM Prescription_Medicines
    WHERE Prescription_No = p_Prescription_No
      AND Medicine_ID = p_Medicine_ID;
END sp_Delete_Prescription_Medicine;
/

CREATE OR REPLACE FUNCTION fn_Delete_Prescription_Medicine (
    p_Prescription_No IN NUMBER,
    p_Medicine_ID     IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Delete_Prescription_Medicine(p_Prescription_No, p_Medicine_ID);
    RETURN 1;
END fn_Delete_Prescription_Medicine;
/


-- ============================================================================
-- 12. INVOICES
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Invoice: one invoice per appointment; appointment must exist and
-- must not be Cancelled (No-show is allowed for a no-show fee, matching the
-- DDL trigger); Issue_Date >= Appointment_Date.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Invoice (
    p_Appointment_ID IN  NUMBER,
    p_Issue_Date     IN  DATE,
    p_Invoice_No     OUT NUMBER
) AS
    v_Appt_Status VARCHAR2(20);
    v_Appt_Date   DATE;
    v_Count       NUMBER;
    v_ID          NUMBER;
BEGIN
    IF p_Appointment_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_ID is required');
    END IF;
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    IF p_Issue_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Issue_Date is required');
    END IF;

    SELECT Status, Appointment_Date INTO v_Appt_Status, v_Appt_Date
    FROM Appointments
    WHERE Appointment_ID = p_Appointment_ID;

    IF v_Appt_Status = 'Cancelled' THEN
        RAISE_APPLICATION_ERROR(-21024,
            'Cannot create an invoice for a Cancelled appointment');
    END IF;

    IF p_Issue_Date < v_Appt_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Issue_Date (' || TO_CHAR(p_Issue_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the appointment date (' || TO_CHAR(v_Appt_Date, 'YYYY-MM-DD') || ')');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Invoices
    WHERE Appointment_ID = p_Appointment_ID;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Appointment ' || p_Appointment_ID || ' already has an invoice (one invoice per appointment)');
    END IF;

    v_ID := seq_invoice_no.NEXTVAL;

    INSERT INTO Invoices (Invoice_No, Appointment_ID, Issue_Date)
    VALUES (v_ID, p_Appointment_ID, p_Issue_Date);

    p_Invoice_No := v_ID;
END sp_Insert_Invoice;
/

CREATE OR REPLACE FUNCTION fn_Insert_Invoice (
    p_Appointment_ID IN NUMBER,
    p_Issue_Date     IN DATE
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Invoice(p_Appointment_ID, p_Issue_Date, v_ID);
    RETURN v_ID;
END fn_Insert_Invoice;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Invoice: re-validates appointment/date, and refuses a new
-- Issue_Date later than a payment already recorded against the invoice
-- (Payment_Date >= Issue_Date must keep holding).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Invoice (
    p_Invoice_No     IN NUMBER,
    p_Appointment_ID IN NUMBER,
    p_Issue_Date     IN DATE
) AS
    v_Appt_Status VARCHAR2(20);
    v_Appt_Date   DATE;
    v_Count       NUMBER;
BEGIN
    IF fn_Invoice_Exists(p_Invoice_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Invoice ' || p_Invoice_No || ' does not exist');
    END IF;

    IF p_Appointment_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Appointment_ID is required');
    END IF;
    IF fn_Appointment_Exists(p_Appointment_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Appointment ' || p_Appointment_ID || ' does not exist');
    END IF;

    IF p_Issue_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Issue_Date is required');
    END IF;

    SELECT Status, Appointment_Date INTO v_Appt_Status, v_Appt_Date
    FROM Appointments
    WHERE Appointment_ID = p_Appointment_ID;

    IF v_Appt_Status = 'Cancelled' THEN
        RAISE_APPLICATION_ERROR(-21024,
            'Cannot keep an invoice for a Cancelled appointment');
    END IF;

    IF p_Issue_Date < v_Appt_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Issue_Date (' || TO_CHAR(p_Issue_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the appointment date (' || TO_CHAR(v_Appt_Date, 'YYYY-MM-DD') || ')');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Invoices
    WHERE Appointment_ID = p_Appointment_ID
      AND Invoice_No <> p_Invoice_No;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Appointment ' || p_Appointment_ID || ' already has another invoice (one invoice per appointment)');
    END IF;

    SELECT COUNT(*) INTO v_Count
    FROM Payments
    WHERE Invoice_No = p_Invoice_No
      AND Payment_Date < p_Issue_Date;
    IF v_Count > 0 THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Issue_Date cannot be later than the date of a payment already recorded for invoice ' || p_Invoice_No);
    END IF;

    UPDATE Invoices
    SET Appointment_ID = p_Appointment_ID,
        Issue_Date     = p_Issue_Date
    WHERE Invoice_No = p_Invoice_No;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Invoice ' || p_Invoice_No || ' does not exist');
    END IF;
END sp_Update_Invoice;
/

CREATE OR REPLACE FUNCTION fn_Update_Invoice (
    p_Invoice_No     IN NUMBER,
    p_Appointment_ID IN NUMBER,
    p_Issue_Date     IN DATE
) RETURN NUMBER AS
BEGIN
    sp_Update_Invoice(p_Invoice_No, p_Appointment_ID, p_Issue_Date);
    RETURN 1;
END fn_Update_Invoice;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Invoice: deletes its payments and service lines first, then the
-- invoice (the project's documented cascade order).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Invoice (
    p_Invoice_No IN NUMBER
) AS
BEGIN
    IF fn_Invoice_Exists(p_Invoice_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Invoice ' || p_Invoice_No || ' does not exist');
    END IF;

    DELETE FROM Payments WHERE Invoice_No = p_Invoice_No;
    DELETE FROM Invoice_Services WHERE Invoice_No = p_Invoice_No;
    DELETE FROM Invoices WHERE Invoice_No = p_Invoice_No;
END sp_Delete_Invoice;
/

CREATE OR REPLACE FUNCTION fn_Delete_Invoice (p_Invoice_No IN NUMBER) RETURN NUMBER AS
BEGIN
    sp_Delete_Invoice(p_Invoice_No);
    RETURN 1;
END fn_Delete_Invoice;
/


-- ============================================================================
-- 13. INVOICE_SERVICES (associative, composite PK)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Invoice_Service: invoice and Active service must exist; Quantity
-- positive whole number; Unit_Price >= 0. If Unit_Price is NULL the current
-- Services.Price is copied as the historical charged price. Unit_Price is
-- stored rounded to 2 decimals (NUMBER(10,2)).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Invoice_Service (
    p_Invoice_No IN NUMBER,
    p_Service_ID IN NUMBER,
    p_Quantity   IN NUMBER,
    p_Unit_Price IN NUMBER
) AS
    v_Unit_Price NUMBER(10,2);
BEGIN
    IF p_Invoice_No IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Invoice_No is required');
    END IF;
    IF fn_Invoice_Exists(p_Invoice_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Invoice ' || p_Invoice_No || ' does not exist');
    END IF;

    IF p_Service_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Service_ID is required');
    END IF;
    IF fn_Service_Exists(p_Service_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Service ' || p_Service_ID || ' does not exist');
    END IF;
    IF fn_Service_Is_Active(p_Service_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21022,
            'Cannot add inactive service ' || p_Service_ID || ' to an invoice');
    END IF;

    IF p_Quantity IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Quantity is required');
    END IF;
    IF p_Quantity <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Quantity must be greater than 0');
    END IF;
    IF p_Quantity <> TRUNC(p_Quantity) THEN
        RAISE_APPLICATION_ERROR(-21006, 'Quantity must be a whole number');
    END IF;
    IF p_Quantity > 99999 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Quantity exceeds the maximum allowed by Quantity NUMBER(5) (99999)');
    END IF;

    IF p_Unit_Price IS NULL THEN
        SELECT Price INTO v_Unit_Price FROM Services WHERE Service_ID = p_Service_ID;
    ELSE
        v_Unit_Price := ROUND(p_Unit_Price, 2);
    END IF;

    IF v_Unit_Price < 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Unit_Price cannot be negative');
    END IF;
    IF v_Unit_Price > 99999999.99 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Unit_Price exceeds the maximum allowed by Unit_Price NUMBER(10,2) (99999999.99)');
    END IF;

    IF fn_Invoice_Service_Exists(p_Invoice_No, p_Service_ID) = 1 THEN
        RAISE_APPLICATION_ERROR(-21004,
            'Service ' || p_Service_ID || ' is already included in invoice ' || p_Invoice_No);
    END IF;

    INSERT INTO Invoice_Services (Invoice_No, Service_ID, Quantity, Unit_Price)
    VALUES (p_Invoice_No, p_Service_ID, p_Quantity, v_Unit_Price);
END sp_Insert_Invoice_Service;
/

CREATE OR REPLACE FUNCTION fn_Insert_Invoice_Service (
    p_Invoice_No IN NUMBER,
    p_Service_ID IN NUMBER,
    p_Quantity   IN NUMBER,
    p_Unit_Price IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Insert_Invoice_Service(p_Invoice_No, p_Service_ID, p_Quantity, p_Unit_Price);
    RETURN 1;
END fn_Insert_Invoice_Service;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Invoice_Service: updates Quantity / Unit_Price of an existing
-- line. The resulting invoice total may not drop below the amount already
-- paid (a check the payment trigger cannot make for line edits).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Invoice_Service (
    p_Invoice_No IN NUMBER,
    p_Service_ID IN NUMBER,
    p_Quantity   IN NUMBER,
    p_Unit_Price IN NUMBER
) AS
    v_Unit_Price NUMBER(10,2);
    v_Old_Qty    NUMBER;
    v_Old_Price  NUMBER;
    v_New_Total  NUMBER;
    v_Paid       NUMBER;
BEGIN
    IF fn_Invoice_Service_Exists(p_Invoice_No, p_Service_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003,
            'Invoice ' || p_Invoice_No || ' does not contain service ' || p_Service_ID);
    END IF;

    IF fn_Service_Is_Active(p_Service_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21022,
            'Cannot keep inactive service ' || p_Service_ID || ' on an invoice');
    END IF;

    IF p_Quantity IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Quantity is required');
    END IF;
    IF p_Quantity <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Quantity must be greater than 0');
    END IF;
    IF p_Quantity <> TRUNC(p_Quantity) THEN
        RAISE_APPLICATION_ERROR(-21006, 'Quantity must be a whole number');
    END IF;
    IF p_Quantity > 99999 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Quantity exceeds the maximum allowed by Quantity NUMBER(5) (99999)');
    END IF;

    IF p_Unit_Price IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Unit_Price is required');
    END IF;
    v_Unit_Price := ROUND(p_Unit_Price, 2);
    IF v_Unit_Price < 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Unit_Price cannot be negative');
    END IF;
    IF v_Unit_Price > 99999999.99 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Unit_Price exceeds the maximum allowed by Unit_Price NUMBER(10,2) (99999999.99)');
    END IF;

    SELECT Quantity, Unit_Price INTO v_Old_Qty, v_Old_Price
    FROM Invoice_Services
    WHERE Invoice_No = p_Invoice_No
      AND Service_ID = p_Service_ID;

    v_New_Total := fn_Invoice_Total(p_Invoice_No)
                   - (v_Old_Qty * v_Old_Price)
                   + (p_Quantity * v_Unit_Price);
    v_Paid := fn_Invoice_Paid(p_Invoice_No);

    IF v_Paid > v_New_Total THEN
        RAISE_APPLICATION_ERROR(-21032,
            'Cannot update this line: invoice ' || p_Invoice_No || ' total would become ' ||
            TO_CHAR(v_New_Total, 'FM9999999990.00') || ', which is less than the amount already paid (' ||
            TO_CHAR(v_Paid, 'FM9999999990.00') || ')');
    END IF;

    UPDATE Invoice_Services
    SET Quantity   = p_Quantity,
        Unit_Price = v_Unit_Price
    WHERE Invoice_No = p_Invoice_No
      AND Service_ID = p_Service_ID;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003,
            'Invoice ' || p_Invoice_No || ' does not contain service ' || p_Service_ID);
    END IF;
END sp_Update_Invoice_Service;
/

CREATE OR REPLACE FUNCTION fn_Update_Invoice_Service (
    p_Invoice_No IN NUMBER,
    p_Service_ID IN NUMBER,
    p_Quantity   IN NUMBER,
    p_Unit_Price IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Update_Invoice_Service(p_Invoice_No, p_Service_ID, p_Quantity, p_Unit_Price);
    RETURN 1;
END fn_Update_Invoice_Service;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Invoice_Service: deleting a line may not reduce the invoice total
-- below the amount already paid. (Deleting the last line of an unpaid invoice
-- is allowed; the invoice total is then 0 and it is treated as Paid.)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Invoice_Service (
    p_Invoice_No IN NUMBER,
    p_Service_ID IN NUMBER
) AS
    v_Qty          NUMBER;
    v_Unit_Price   NUMBER;
    v_Remaining    NUMBER;
    v_Paid         NUMBER;
BEGIN
    IF fn_Invoice_Service_Exists(p_Invoice_No, p_Service_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003,
            'Invoice ' || p_Invoice_No || ' does not contain service ' || p_Service_ID);
    END IF;

    SELECT Quantity, Unit_Price INTO v_Qty, v_Unit_Price
    FROM Invoice_Services
    WHERE Invoice_No = p_Invoice_No
      AND Service_ID = p_Service_ID;

    v_Remaining := fn_Invoice_Total(p_Invoice_No) - (v_Qty * v_Unit_Price);
    v_Paid      := fn_Invoice_Paid(p_Invoice_No);

    IF v_Paid > v_Remaining THEN
        RAISE_APPLICATION_ERROR(-21032,
            'Cannot delete this line: invoice ' || p_Invoice_No || ' total would become ' ||
            TO_CHAR(v_Remaining, 'FM9999999990.00') || ', which is less than the amount already paid (' ||
            TO_CHAR(v_Paid, 'FM9999999990.00') || ')');
    END IF;

    DELETE FROM Invoice_Services
    WHERE Invoice_No = p_Invoice_No
      AND Service_ID = p_Service_ID;
END sp_Delete_Invoice_Service;
/

CREATE OR REPLACE FUNCTION fn_Delete_Invoice_Service (
    p_Invoice_No IN NUMBER,
    p_Service_ID IN NUMBER
) RETURN NUMBER AS
BEGIN
    sp_Delete_Invoice_Service(p_Invoice_No, p_Service_ID);
    RETURN 1;
END fn_Delete_Invoice_Service;
/


-- ============================================================================
-- 14. PAYMENTS
-- ============================================================================

-- ----------------------------------------------------------------------------
-- sp_Insert_Payment: invoice must exist; the recording employee must be an
-- ACTIVE General_Employee; Amount_Paid > 0; Payment_Date >= Issue_Date;
-- Payment_Method in its controlled domain; and the cumulative payments may
-- not exceed the invoice total (fn_Invoice_Total).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Insert_Payment (
    p_Invoice_No              IN  NUMBER,
    p_Created_By_Employee_ID  IN  NUMBER,
    p_Amount_Paid             IN  NUMBER,
    p_Payment_Date            IN  DATE,
    p_Payment_Method          IN  VARCHAR2,
    p_Payment_No              OUT NUMBER
) AS
    v_Amount       NUMBER(10,2);
    v_Method       VARCHAR2(20);
    v_Issue_Date   DATE;
    v_Total        NUMBER;
    v_Paid         NUMBER;
    v_ID           NUMBER;
BEGIN
    IF p_Invoice_No IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Invoice_No is required');
    END IF;
    IF fn_Invoice_Exists(p_Invoice_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Invoice ' || p_Invoice_No || ' does not exist');
    END IF;

    IF p_Created_By_Employee_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Created_By_Employee_ID is required');
    END IF;
    IF fn_Employee_Exists(p_Created_By_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Employee ' || p_Created_By_Employee_ID || ' does not exist');
    END IF;
    IF fn_General_Employee_Exists(p_Created_By_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21023,
            'Employee ' || p_Created_By_Employee_ID || ' is not a General Employee and cannot record payments');
    END IF;
    IF fn_General_Employee_Is_Active(p_Created_By_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21023,
            'Employee ' || p_Created_By_Employee_ID || ' is not active and cannot record payments');
    END IF;

    IF p_Amount_Paid IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Amount_Paid is required');
    END IF;
    v_Amount := ROUND(p_Amount_Paid, 2);
    IF v_Amount <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Amount_Paid must be greater than 0');
    END IF;
    IF v_Amount > 99999999.99 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Amount_Paid exceeds the maximum allowed by Amount_Paid NUMBER(10,2) (99999999.99)');
    END IF;

    IF p_Payment_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Payment_Date is required');
    END IF;

    v_Method := fn_Require_Domain(p_Payment_Method, 'Payment_Method', 'Cash,Card,Bank Transfer,Insurance');

    SELECT Issue_Date INTO v_Issue_Date FROM Invoices WHERE Invoice_No = p_Invoice_No;
    IF p_Payment_Date < v_Issue_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Payment_Date (' || TO_CHAR(p_Payment_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the invoice Issue_Date (' || TO_CHAR(v_Issue_Date, 'YYYY-MM-DD') || ')');
    END IF;

    v_Total := fn_Invoice_Total(p_Invoice_No);
    v_Paid  := fn_Invoice_Paid(p_Invoice_No);

    IF v_Paid + v_Amount > v_Total THEN
        RAISE_APPLICATION_ERROR(-21030,
            'Payment exceeds the invoice total. Invoice total: ' || TO_CHAR(v_Total, 'FM9999999990.00') ||
            ', already paid: ' || TO_CHAR(v_Paid, 'FM9999999990.00') ||
            ', outstanding: ' || TO_CHAR(v_Total - v_Paid, 'FM9999999990.00') ||
            ', attempted payment: ' || TO_CHAR(v_Amount, 'FM9999999990.00'));
    END IF;

    v_ID := seq_payment_no.NEXTVAL;

    INSERT INTO Payments (
        Payment_No, Invoice_No, Created_By_Employee_ID,
        Amount_Paid, Payment_Date, Payment_Method
    ) VALUES (
        v_ID, p_Invoice_No, p_Created_By_Employee_ID,
        v_Amount, p_Payment_Date, v_Method
    );

    p_Payment_No := v_ID;
END sp_Insert_Payment;
/

CREATE OR REPLACE FUNCTION fn_Insert_Payment (
    p_Invoice_No             IN NUMBER,
    p_Created_By_Employee_ID IN NUMBER,
    p_Amount_Paid            IN NUMBER,
    p_Payment_Date           IN DATE,
    p_Payment_Method         IN VARCHAR2
) RETURN NUMBER AS
    v_ID NUMBER;
BEGIN
    sp_Insert_Payment(
        p_Invoice_No, p_Created_By_Employee_ID, p_Amount_Paid,
        p_Payment_Date, p_Payment_Method, v_ID
    );
    RETURN v_ID;
END fn_Insert_Payment;
/

-- ----------------------------------------------------------------------------
-- sp_Update_Payment: re-validates everything. The row being updated is
-- excluded from the "already paid" sum so its old amount is not double
-- counted, then the new amount is checked against the invoice total.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Update_Payment (
    p_Payment_No             IN NUMBER,
    p_Invoice_No             IN NUMBER,
    p_Created_By_Employee_ID IN NUMBER,
    p_Amount_Paid            IN NUMBER,
    p_Payment_Date           IN DATE,
    p_Payment_Method         IN VARCHAR2
) AS
    v_Amount     NUMBER(10,2);
    v_Method     VARCHAR2(20);
    v_Issue_Date DATE;
    v_Total      NUMBER;
    v_Paid_Other NUMBER;
BEGIN
    IF fn_Payment_Exists(p_Payment_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Payment ' || p_Payment_No || ' does not exist');
    END IF;

    IF p_Invoice_No IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Invoice_No is required');
    END IF;
    IF fn_Invoice_Exists(p_Invoice_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Invoice ' || p_Invoice_No || ' does not exist');
    END IF;

    IF p_Created_By_Employee_ID IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Created_By_Employee_ID is required');
    END IF;
    IF fn_Employee_Exists(p_Created_By_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Employee ' || p_Created_By_Employee_ID || ' does not exist');
    END IF;
    IF fn_General_Employee_Exists(p_Created_By_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21023,
            'Employee ' || p_Created_By_Employee_ID || ' is not a General Employee and cannot record payments');
    END IF;
    IF fn_General_Employee_Is_Active(p_Created_By_Employee_ID) = 0 THEN
        RAISE_APPLICATION_ERROR(-21023,
            'Employee ' || p_Created_By_Employee_ID || ' is not active and cannot record payments');
    END IF;

    IF p_Amount_Paid IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Amount_Paid is required');
    END IF;
    v_Amount := ROUND(p_Amount_Paid, 2);
    IF v_Amount <= 0 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Amount_Paid must be greater than 0');
    END IF;
    IF v_Amount > 99999999.99 THEN
        RAISE_APPLICATION_ERROR(-21006, 'Amount_Paid exceeds the maximum allowed by Amount_Paid NUMBER(10,2) (99999999.99)');
    END IF;

    IF p_Payment_Date IS NULL THEN
        RAISE_APPLICATION_ERROR(-21000, 'Payment_Date is required');
    END IF;

    v_Method := fn_Require_Domain(p_Payment_Method, 'Payment_Method', 'Cash,Card,Bank Transfer,Insurance');

    SELECT Issue_Date INTO v_Issue_Date FROM Invoices WHERE Invoice_No = p_Invoice_No;
    IF p_Payment_Date < v_Issue_Date THEN
        RAISE_APPLICATION_ERROR(-21025,
            'Payment_Date (' || TO_CHAR(p_Payment_Date, 'YYYY-MM-DD') ||
            ') cannot be earlier than the invoice Issue_Date (' || TO_CHAR(v_Issue_Date, 'YYYY-MM-DD') || ')');
    END IF;

    v_Total      := fn_Invoice_Total(p_Invoice_No);
    v_Paid_Other := fn_Invoice_Paid(p_Invoice_No, p_Payment_No);

    IF v_Paid_Other + v_Amount > v_Total THEN
        RAISE_APPLICATION_ERROR(-21030,
            'Payment exceeds the invoice total. Invoice total: ' || TO_CHAR(v_Total, 'FM9999999990.00') ||
            ', paid by other payments: ' || TO_CHAR(v_Paid_Other, 'FM9999999990.00') ||
            ', outstanding: ' || TO_CHAR(v_Total - v_Paid_Other, 'FM9999999990.00') ||
            ', attempted payment: ' || TO_CHAR(v_Amount, 'FM9999999990.00'));
    END IF;

    UPDATE Payments
    SET Invoice_No              = p_Invoice_No,
        Created_By_Employee_ID  = p_Created_By_Employee_ID,
        Amount_Paid             = v_Amount,
        Payment_Date            = p_Payment_Date,
        Payment_Method          = v_Method
    WHERE Payment_No = p_Payment_No;

    IF SQL%ROWCOUNT = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Payment ' || p_Payment_No || ' does not exist');
    END IF;
END sp_Update_Payment;
/

CREATE OR REPLACE FUNCTION fn_Update_Payment (
    p_Payment_No             IN NUMBER,
    p_Invoice_No             IN NUMBER,
    p_Created_By_Employee_ID IN NUMBER,
    p_Amount_Paid            IN NUMBER,
    p_Payment_Date           IN DATE,
    p_Payment_Method         IN VARCHAR2
) RETURN NUMBER AS
BEGIN
    sp_Update_Payment(
        p_Payment_No, p_Invoice_No, p_Created_By_Employee_ID,
        p_Amount_Paid, p_Payment_Date, p_Payment_Method
    );
    RETURN 1;
END fn_Update_Payment;
/

-- ----------------------------------------------------------------------------
-- sp_Delete_Payment: removes one payment; the invoice simply becomes less
-- paid (its derived Payment_Status follows automatically through the view).
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE sp_Delete_Payment (
    p_Payment_No IN NUMBER
) AS
BEGIN
    IF fn_Payment_Exists(p_Payment_No) = 0 THEN
        RAISE_APPLICATION_ERROR(-21003, 'Payment ' || p_Payment_No || ' does not exist');
    END IF;

    DELETE FROM Payments WHERE Payment_No = p_Payment_No;
END sp_Delete_Payment;
/

CREATE OR REPLACE FUNCTION fn_Delete_Payment (p_Payment_No IN NUMBER) RETURN NUMBER AS
BEGIN
    sp_Delete_Payment(p_Payment_No);
    RETURN 1;
END fn_Delete_Payment;
/


-- ============================================================================
-- USAGE EXAMPLES (comments only - nothing below is executed by this script)
-- ============================================================================
--
-- Example 1 - Patient CRUD with functions (all calls in one transaction):
--
-- DECLARE
--     v_Patient_ID NUMBER;
--     v_Rows       NUMBER;
-- BEGIN
--     v_Patient_ID := fn_Insert_Patient(
--         'Nora', 'Sam', 'Ali', DATE '1995-04-10', 'Female', '0551234567',
--         'Riyadh', NULL, NULL, 'Active');
--
--     v_Rows := fn_Update_Patient(
--         v_Patient_ID, 'Nora', 'Sam', 'Ali', DATE '1995-04-10', 'Female',
--         '0551234567', 'Jeddah', 'New Street', 'Al-Rawdah', 'Active');
--
--     -- 0 = deactivated (had appointments) or 1 = physically deleted
--     v_Rows := fn_Delete_Patient(v_Patient_ID);
--     COMMIT;
-- EXCEPTION
--     WHEN OTHERS THEN ROLLBACK; RAISE;
-- END;
-- /
--
-- Example 2 - Employee + subtype atomically (total specialization):
--
-- DECLARE
--     v_Employee_ID NUMBER;
-- BEGIN
--     v_Employee_ID := fn_Insert_Employee(
--         'Maha', 'Adel', 'Nasser', '0555555555', 'Riyadh', NULL, NULL,
--         12000, SYSDATE, 'Active');
--     sp_Insert_Doctor(v_Employee_ID, 'Pediatrics', 'LIC-2026-0001');
--     COMMIT;
-- EXCEPTION
--     WHEN OTHERS THEN ROLLBACK; RAISE;
-- END;
-- /
--
-- Example 3 - Prescription with its medicine line, then invoice with a line
-- and a payment, all committed together:
--
-- DECLARE
--     -- Use the IDs of an existing, non-cancelled appointment (without a
--     -- medical record / invoice yet), an active medicine, an active service
--     -- and an active general employee from your own data.
--     v_Appointment_ID           NUMBER := 1;
--     v_Medicine_ID              NUMBER := 1;
--     v_Service_ID               NUMBER := 1;
--     v_Receptionist_Employee_ID NUMBER := 13;
--     v_Prescription_No          NUMBER;
--     v_Invoice_No               NUMBER;
--     v_Payment_No               NUMBER;
-- BEGIN
--     v_Prescription_No := fn_Insert_Prescription(v_Appointment_ID, SYSDATE, 'After meals');
--     sp_Insert_Prescription_Medicine(v_Prescription_No, v_Medicine_ID, '1 tablet', 'Twice daily', 5);
--
--     v_Invoice_No := fn_Insert_Invoice(v_Appointment_ID, SYSDATE);
--     -- NULL Unit_Price copies the current Services.Price as the historical price
--     sp_Insert_Invoice_Service(v_Invoice_No, v_Service_ID, 1, NULL);
--     v_Payment_No := fn_Insert_Payment(v_Invoice_No, v_Receptionist_Employee_ID, 100, SYSDATE, 'Cash');
--     COMMIT;
-- EXCEPTION
--     WHEN OTHERS THEN ROLLBACK; RAISE;
-- END;
-- /
--
-- ============================================================================
-- END OF MODIFICATION PROCEDURES AND FUNCTIONS
-- ============================================================================
