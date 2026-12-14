/*
    Adds Offshore MOQ grouping to DESIGN_ORDERS (OFFSHORE_MOQ_GROUPING_PLAN.md, T1).

    groupedDesign  The partner design ID. Set on every active demand row of both designs of a pair.
    groupedPo      The partner's PO number. Set only on a design whose partner was ordered first.

    Both columns are nullable, and every existing INSERT into DESIGN_ORDERS names its columns, so the
    code and stored procedures in use now keep working. [status] keeps its meaning.

    Each column takes the exact type of the column it holds a value of: groupedDesign copies
    DESIGN_ORDERS.design and groupedPo copies DESIGN_ORDERS.po. Step 1 shows both types.

    The script can run more than once: it adds a column or index only when it is missing.

    Filtered indexes need ANSI_NULLS and QUOTED_IDENTIFIER ON for every INSERT, UPDATE and DELETE on
    the table. Step 1 lists any procedure, function or trigger that touches DESIGN_ORDERS and was
    created with either setting OFF. If it lists anything, stop and recreate those modules with both
    settings ON first, or they will fail once the indexes exist.
*/

-- 1. Preview: the source column types, and modules that would break with a filtered index.
SELECT c.name AS columnName, t.name AS typeName, c.max_length, c.[precision], c.scale, c.is_nullable
FROM sys.columns c
JOIN sys.types t ON t.user_type_id = c.user_type_id
WHERE c.[object_id] = OBJECT_ID(N'dbo.DESIGN_ORDERS')
    AND c.name IN (N'design', N'po', N'groupedDesign', N'groupedPo');

SELECT OBJECT_SCHEMA_NAME(m.[object_id]) AS schemaName, OBJECT_NAME(m.[object_id]) AS objectName,
    m.uses_ansi_nulls, m.uses_quoted_identifier
FROM sys.sql_modules m
WHERE m.[definition] LIKE N'%DESIGN[_]ORDERS%'
    AND (m.uses_ansi_nulls = 0 OR m.uses_quoted_identifier = 0);
GO

-- 2. Add the columns if they are missing, each with its source column's type.
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

DECLARE @columns TABLE (newColumn SYSNAME, sourceColumn SYSNAME);
INSERT INTO @columns (newColumn, sourceColumn)
VALUES (N'groupedDesign', N'design'), (N'groupedPo', N'po');

DECLARE @newColumn SYSNAME, @sourceColumn SYSNAME, @type NVARCHAR(200), @sql NVARCHAR(MAX);

DECLARE columnCursor CURSOR LOCAL FAST_FORWARD FOR
    SELECT newColumn, sourceColumn FROM @columns;
OPEN columnCursor;
FETCH NEXT FROM columnCursor INTO @newColumn, @sourceColumn;

WHILE @@FETCH_STATUS = 0
BEGIN
    IF COL_LENGTH(N'dbo.DESIGN_ORDERS', @newColumn) IS NULL
    BEGIN
        SELECT @type = QUOTENAME(t.name) +
            CASE
                WHEN t.name IN (N'varchar', N'char', N'varbinary', N'binary')
                    THEN N'(' + CASE WHEN c.max_length = -1 THEN N'MAX' ELSE CAST(c.max_length AS NVARCHAR(10)) END + N')'
                WHEN t.name IN (N'nvarchar', N'nchar')
                    THEN N'(' + CASE WHEN c.max_length = -1 THEN N'MAX' ELSE CAST(c.max_length / 2 AS NVARCHAR(10)) END + N')'
                WHEN t.name IN (N'decimal', N'numeric')
                    THEN N'(' + CAST(c.[precision] AS NVARCHAR(10)) + N', ' + CAST(c.scale AS NVARCHAR(10)) + N')'
                ELSE N''
            END +
            CASE WHEN c.collation_name IS NOT NULL THEN N' COLLATE ' + c.collation_name ELSE N'' END
        FROM sys.columns c
        JOIN sys.types t ON t.user_type_id = c.user_type_id
        WHERE c.[object_id] = OBJECT_ID(N'dbo.DESIGN_ORDERS') AND c.name = @sourceColumn;

        IF @type IS NULL
            THROW 50000, 'DESIGN_ORDERS source column for MOQ grouping not found.', 1;

        SET @sql = N'ALTER TABLE dbo.DESIGN_ORDERS ADD ' + QUOTENAME(@newColumn) + N' ' + @type + N' NULL;';
        PRINT @sql;
        EXEC sys.sp_executesql @sql;
        SET @type = NULL;
    END;

    FETCH NEXT FROM columnCursor INTO @newColumn, @sourceColumn;
END;

CLOSE columnCursor;
DEALLOCATE columnCursor;
GO

-- 3. Add the filtered indexes for the reverse lookups (a partner's rows, and the designs waiting on a PO).
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE [object_id] = OBJECT_ID(N'dbo.DESIGN_ORDERS') AND name = N'IX_DESIGN_ORDERS_groupedDesign_active'
)
    CREATE NONCLUSTERED INDEX IX_DESIGN_ORDERS_groupedDesign_active
        ON dbo.DESIGN_ORDERS (groupedDesign)
        INCLUDE (design, vendor, po, orderType, [status], groupedPo)
        WHERE groupedDesign IS NOT NULL AND [status] < 2;
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE [object_id] = OBJECT_ID(N'dbo.DESIGN_ORDERS') AND name = N'IX_DESIGN_ORDERS_groupedPo_active'
)
    CREATE NONCLUSTERED INDEX IX_DESIGN_ORDERS_groupedPo_active
        ON dbo.DESIGN_ORDERS (groupedPo)
        INCLUDE (design, vendor, po, orderType, [status], groupedDesign)
        WHERE groupedPo IS NOT NULL AND [status] < 2;
GO

-- 4. Verify: both columns match their source types, both indexes exist, and no row is linked yet.
SELECT c.name AS columnName, t.name AS typeName, c.max_length, c.is_nullable, c.collation_name
FROM sys.columns c
JOIN sys.types t ON t.user_type_id = c.user_type_id
WHERE c.[object_id] = OBJECT_ID(N'dbo.DESIGN_ORDERS')
    AND c.name IN (N'design', N'po', N'groupedDesign', N'groupedPo')
ORDER BY c.name;

SELECT name, filter_definition
FROM sys.indexes
WHERE [object_id] = OBJECT_ID(N'dbo.DESIGN_ORDERS')
    AND name IN (N'IX_DESIGN_ORDERS_groupedDesign_active', N'IX_DESIGN_ORDERS_groupedPo_active');

SELECT
    SUM(CASE WHEN groupedDesign IS NOT NULL THEN 1 ELSE 0 END) AS groupedDesignRows,
    SUM(CASE WHEN groupedPo IS NOT NULL THEN 1 ELSE 0 END) AS groupedPoRows
FROM dbo.DESIGN_ORDERS;
GO
