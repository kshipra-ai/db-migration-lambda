const { Client } = require('pg');
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');

const dbConfig = {
  host: process.env.DB_HOST,
  port: parseInt(process.env.DB_PORT || '5432'),
  database: process.env.DB_NAME,
  user: process.env.DB_USER,
  password: process.env.DB_PASSWORD,
  ssl: { rejectUnauthorized: false }
};

function calculateChecksum(sql) {
  const hash = crypto.createHash('md5');
  hash.update(sql, 'utf8');
  // Use first 7 hex chars to stay within PostgreSQL integer range (-2147483648 to 2147483647)
  return parseInt(hash.digest('hex').substring(0, 7), 16);
}

function parseMigrationFile(filename) {
  const match = filename.match(/V(\d+)__(.*?)\.sql$/);
  if (!match) return null;
  return {
    version: match[1],
    description: match[2].replace(/_/g, ' '),
    filename: filename
  };
}

// The DB password is read from SSM (/kshipra/<env>/db/password) when DB_PASSWORD is not set,
// so it does not have to sit in the Lambda's settings.
async function loadDbPassword() {
  if (dbConfig.password) return;
  const { SSMClient, GetParameterCommand } = require('@aws-sdk/client-ssm');
  const name = `/kshipra/${process.env.ENVIRONMENT}/db/password`;
  const out = await new SSMClient({}).send(new GetParameterCommand({ Name: name, WithDecryption: true }));
  if (!out.Parameter || !out.Parameter.Value) throw new Error(`SSM parameter ${name} is empty`);
  dbConfig.password = out.Parameter.Value;
}

exports.handler = async (event) => {
  console.log('Starting DB migration for', process.env.ENVIRONMENT);
  console.log('Database:', process.env.DB_HOST + '/' + process.env.DB_NAME);
  console.log('DB User:', process.env.DB_USER);
  await loadDbPassword();
  
  // If event contains 'queryOnly', just return current state
  if (event && event.queryOnly) {
    const client = new Client(dbConfig);
    try {
      await client.connect();
      
      // If custom query provided, run it
      if (event.query) {
        const result = await client.query(event.query);
        await client.end();
        return {
          statusCode: 200,
          body: JSON.stringify({
            message: 'Query completed',
            rows: result.rows
          })
        };
      }
      
      // Default: return migration history
      const result = await client.query('SELECT version, description, checksum, installed_on FROM kshipra_core.flyway_schema_history WHERE success = true ORDER BY installed_rank');
      await client.end();
      return {
        statusCode: 200,
        body: JSON.stringify({
          message: 'Query completed',
          migrations: result.rows
        })
      };
    } catch (error) {
      return {
        statusCode: 500,
        body: JSON.stringify({ message: 'Failed', error: error.message })
      };
    }
  }
  
  // If event contains 'runFix', execute fix_partners.sql
  if (event && event.runFix) {
    const client = new Client(dbConfig);
    try {
      await client.connect();
      const fixSql = fs.readFileSync(path.join(__dirname, 'fix_partners.sql'), 'utf8');
      await client.query(fixSql);
      await client.end();
      return {
        statusCode: 200,
        body: JSON.stringify({
          message: 'Fix applied successfully'
        })
      };
    } catch (error) {
      return {
        statusCode: 500,
        body: JSON.stringify({ message: 'Failed', error: error.message })
      };
    }
  }
  
  const client = new Client(dbConfig);
  
  try {
    await client.connect();
    console.log('Connected to database');
    
    await client.query(`
      CREATE SCHEMA IF NOT EXISTS kshipra_core;
      CREATE TABLE IF NOT EXISTS kshipra_core.flyway_schema_history (
        installed_rank INT PRIMARY KEY,
        version VARCHAR(50),
        description VARCHAR(200),
        type VARCHAR(20),
        script VARCHAR(1000),
        checksum INTEGER,
        installed_by VARCHAR(100),
        installed_on TIMESTAMP DEFAULT NOW(),
        execution_time INTEGER,
        success BOOLEAN
      );
    `);
    
    const result = await client.query('SELECT version, checksum FROM kshipra_core.flyway_schema_history WHERE success = true');
    const applied = new Map(result.rows.map(r => [r.version, r.checksum]));
    
    console.log('Current state:', applied.size, 'migrations applied');
    
    const migrationsDir = path.join(__dirname, 'migrations');
    const files = fs.readdirSync(migrationsDir)
      .filter(f => f.match(/^V\d+__.*\.sql$/))
      .map(f => parseMigrationFile(f))
      .filter(Boolean)
      .sort((a, b) => parseInt(a.version) - parseInt(b.version));
    
    console.log('Found', files.length, 'migration files');
    
    let appliedCount = 0;
    let skippedCount = 0;
    let currentRank = applied.size; // Track next rank to use
    
    for (const mig of files) {
      const filePath = path.join(migrationsDir, mig.filename);
      const sql = fs.readFileSync(filePath, 'utf8');
      const checksum = calculateChecksum(sql);
      
      if (applied.has(mig.version)) {
        // Skip already applied migrations
        console.log('Skipping V' + mig.version + ': already applied');
        skippedCount++;
        continue;
      }
      
      console.log('Applying V' + mig.version + ':', mig.description);
      const start = Date.now();
      
      try {
        await client.query('BEGIN');
        await client.query(sql);
        
        const execTime = Date.now() - start;
        currentRank++;
        await client.query(`
          INSERT INTO kshipra_core.flyway_schema_history 
          (installed_rank, version, description, type, script, checksum, installed_by, execution_time, success)
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
        `, [currentRank, mig.version, mig.description, 'SQL', mig.filename, checksum, 'lambda', execTime, true]);
        
        await client.query('COMMIT');
        console.log('Applied V' + mig.version, '(' + execTime + 'ms)');
        appliedCount++;
      } catch (error) {
        await client.query('ROLLBACK');

        // Only skip if the object genuinely already exists (applied outside this runner).
        // All other errors are real failures — surface them so they get fixed.
        if (error.message.includes('already exists')) {
          console.warn('V' + mig.version + ' skipped — object already exists, marking as applied:', error.message);
          try {
            currentRank++;
            await client.query(`
              INSERT INTO kshipra_core.flyway_schema_history
              (installed_rank, version, description, type, script, checksum, installed_by, execution_time, success)
              VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
            `, [currentRank, mig.version, mig.description, 'SQL', mig.filename, checksum, 'lambda-skipped', 0, true]);
            skippedCount++;
          } catch (insertError) {
            console.error('Failed to insert history for V' + mig.version + ':', insertError.message);
            throw insertError;
          }
        } else {
          console.error('Failed V' + mig.version + ':', error.message);
          throw error;
        }
      }
    }
    
    await client.end();
    
    console.log('Migration complete!');
    console.log('Applied:', appliedCount);
    console.log('Skipped:', skippedCount);
    console.log('Total:', currentRank);
    
    return {
      statusCode: 200,
      body: JSON.stringify({
        message: 'Success',
        applied: appliedCount,
        skipped: skippedCount,
        total: currentRank
      })
    };
  } catch (error) {
    console.error('Migration failed:', error);
    try { await client.end(); } catch (e) {}
    return {
      statusCode: 500,
      body: JSON.stringify({
        message: 'Failed',
        error: error.message
      })
    };
  }
};
