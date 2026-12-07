DECLARE @designId VARCHAR(20) = '';
DECLARE @po VARCHAR(6) = '';
DECLARE @newCost DECIMAL(10,2) = 0;

IF @newCost = 0 RETURN;

UPDATE a
SET a.UNIT_PRICE = @newCost, 
    a.ORIG_UNIT_COST = @newCost, 
    a.GROSS_LINE_DLR = (a.ORIG_ORDER_QTY * @newCost), 
    a.ORIG_PO_DLR = (a.ORIG_ORDER_QTY * @newCost)
FROM CRCDATA.DBO.PO11 a
WHERE a.ITEM_NUMB = @designId and a.PO_NUMB = @po

UPDATE a
SET a.GROSS_PO_DLR = (
    SELECT SUM(CAST(b.GROSS_LINE_DLR AS DECIMAL(10, 2)))
    FROM CRCDATA.DBO.PO11 b
    WHERE b.PO_NUMB = a.PO_NUMB
)
FROM CRCDATA.DBO.PO10 a
WHERE a.PO_NUMB = @po;